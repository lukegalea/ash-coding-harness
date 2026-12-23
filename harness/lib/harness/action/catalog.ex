defmodule Harness.Action.Catalog do
  @moduledoc """
  The command catalog:
  the typed declaration of the intent-level shell verbs — the general
  contract applied to the one surface still taking raw strings.

  Every verb declares its arguments (types, allowed values), its effect
  class (`:observation` reads the world, `:effect` changes it), its exit
  semantics (the non-zero exits that are *answers*, not failures), its
  idempotency, and its policy lane. The model declares `{verb, params}`,
  never a string: `Harness.Action.Run` validates, gates, composes, and
  executes with the kit shell's discipline (`Harness.Tools.ShellGuard`
  still fences the composed command — defense in depth, unchanged; the
  raw `shell` tool and its allow-list stay untouched as the fallback).

  Validation errors teach the contract (the apply_edit pattern): an
  unknown value names the allowed values, an unknown field names the
  verb's fields. Policy is carried as types: `git.push` has no force
  field and its refspec grammar admits a plain branch name only, so
  force-push is *unrepresentable* in the verb's shape, not forbidden;
  the verb sits on the `:reserved` lane and the mission scope gates it.
  Destructive git ops (`git.clean`, `git.commit`) carry `kind: :effect`
  and are checked against the run's mission write scope (`authorize/3`)
  when one exists.

  The verbs are the census's initial set: the heads that dominate the
  bench corpora's shell calls. Everything else keeps the raw `shell`
  tool — the journaled discretion fallback whose every call is a
  catalog-gap signal induction mines for the next verb.

  MCP note: no MCP work in this slice. This declaration format is the
  future unifier — an MCP server's schemas fold in as catalog entries
  (typed verb → args → effect class → exit semantics), the same surface
  `tool_call.ex` publishes to the model.
  """

  alias AshAgentTools.Kit
  alias Harness.Mission.PathScope

  defstruct [
    :name,
    :kind,
    :lane,
    :cwd,
    :args,
    :idempotent,
    :exit_meanings,
    :summary,
    aliases: %{}
  ]

  @type kind :: :observation | :effect
  @type lane :: :routine | :reserved
  @type cwd_class :: :root | :app

  @typedoc """
  One argument's declaration: type (`:string`, `:boolean`, `:integer`,
  `:branch_name`, `{:list, :path}` workspace-root-relative, `{:list,
  :app_path}` root-relative under `harness/`, `{:list, :raw}` plain
  non-path tokens such as a port verb's flags and identifiers), whether
  it is required, its allowed values or numeric range, and its default.
  """
  @type arg_spec :: %{
          required(:type) =>
            :string
            | :boolean
            | :integer
            | :branch_name
            | {:list, :path}
            | {:list, :app_path}
            | {:list, :raw},
          optional(:required) => boolean(),
          optional(:allowed) => [String.t()],
          optional(:min) => integer(),
          optional(:max) => integer(),
          optional(:default) => term(),
          optional(:doc) => String.t()
        }

  @type t :: %__MODULE__{
          name: String.t(),
          kind: kind(),
          lane: lane(),
          cwd: cwd_class(),
          args: %{String.t() => arg_spec()},
          idempotent: boolean(),
          exit_meanings: %{non_neg_integer() => String.t()},
          summary: String.t(),
          aliases: %{String.t() => String.t()}
        }

  @app_dir "harness"

  # --- the declarations -------------------------------------------------------

  @verbs %{
    "git.status" => %{
      name: "git.status",
      kind: :observation,
      lane: :routine,
      cwd: :root,
      args: %{
        "mode" => %{
          type: :string,
          allowed: ["short", "porcelain"],
          doc: "short | porcelain: the compact status forms"
        }
      },
      idempotent: true,
      exit_meanings: %{},
      summary: "The worktree's changed files (paths are workspace-root-relative)."
    },
    "git.diff" => %{
      name: "git.diff",
      kind: :observation,
      lane: :routine,
      cwd: :root,
      args: %{
        "stat" => %{type: :boolean, doc: "true: the --stat summary instead of the patch"},
        "paths" => %{type: {:list, :path}, doc: "Limit the diff to these paths"}
      },
      idempotent: true,
      exit_meanings: %{},
      summary: "The uncommitted changes (optionally --stat, optionally limited to paths)."
    },
    "git.log" => %{
      name: "git.log",
      kind: :observation,
      lane: :routine,
      cwd: :root,
      args: %{
        "count" => %{
          type: :integer,
          min: 1,
          max: 100,
          default: 8,
          doc: "how many commits (oneline)"
        },
        "paths" => %{type: {:list, :path}, doc: "only commits touching these paths"}
      },
      idempotent: true,
      exit_meanings: %{},
      aliases: %{"path" => "paths", "limit" => "count"},
      summary: "Recent commits, oneline, newest first (optionally limited to paths)."
    },
    "git.clean" => %{
      name: "git.clean",
      kind: :effect,
      lane: :routine,
      cwd: :root,
      args: %{
        "paths" => %{
          type: {:list, :path},
          required: true,
          doc:
            "the untracked files to remove, workspace-root-relative — named, never a bare -xdir"
        }
      },
      idempotent: true,
      exit_meanings: %{},
      summary:
        "Remove the named untracked files (git clean -f -- paths). A destructive, effect-class verb: the mission's write scope gates the paths."
    },
    "git.commit" => %{
      name: "git.commit",
      kind: :effect,
      lane: :routine,
      cwd: :root,
      args: %{
        "message" => %{type: :string, required: true, doc: "the commit message (-m)"},
        "all" => %{type: :boolean, doc: "true: stage every tracked change first (-a)"},
        "paths" => %{type: {:list, :path}, doc: "commit only these paths' changes"}
      },
      idempotent: false,
      exit_meanings: %{},
      summary:
        "Commit staged (or -a) changes with a message. An effect-class verb; pushes are a separate, reserved verb."
    },
    "git.push" => %{
      name: "git.push",
      kind: :effect,
      lane: :reserved,
      cwd: :root,
      args: %{
        "remote" => %{type: :string, default: "origin", doc: "the remote (default origin)"},
        "refspec" => %{
          type: :branch_name,
          required: true,
          doc:
            "a plain branch name. Force forms (+branch, --force), colon refspecs and flags are unrepresentable in this shape: there is no force field"
        }
      },
      idempotent: true,
      exit_meanings: %{},
      summary:
        "Push a branch to a remote. Reserved lane: the mission scope gates it to the person gate — the catalog auto-approves no push."
    },
    "mix.format" => %{
      name: "mix.format",
      kind: :effect,
      lane: :routine,
      cwd: :app,
      args: %{
        "paths" => %{
          type: {:list, :app_path},
          required: true,
          doc: "files to format, workspace-root-relative under harness/"
        },
        "check" => %{
          type: :boolean,
          doc: "true: --check-formatted — exit 1 means format_needed, nothing is written"
        }
      },
      idempotent: true,
      exit_meanings: %{1 => "format_needed"},
      summary: "Format the named files (mix format), or check them (--check-formatted)."
    },
    "mix.codegen" => %{
      name: "mix.codegen",
      kind: :effect,
      lane: :routine,
      cwd: :app,
      args: %{
        "name" => %{type: :string, required: true, doc: "the migration name"},
        "yes" => %{type: :boolean, doc: "true: accept the generated snapshots (--yes)"}
      },
      idempotent: false,
      exit_meanings: %{},
      summary: "Generate snapshots and migrations for the Ash resources (mix ash.codegen)."
    },
    "mix.compile" => %{
      name: "mix.compile",
      kind: :effect,
      lane: :routine,
      cwd: :app,
      args: %{
        "env" => %{
          type: :string,
          allowed: ["dev", "test"],
          doc: "dev | test: the MIX_ENV to compile; omit to keep the run's own"
        }
      },
      idempotent: true,
      exit_meanings: %{},
      summary:
        "Compile the workspace's Mix app (mix compile): the feedback a worker needs before its tests run."
    },
    "mix.test" => %{
      name: "mix.test",
      kind: :effect,
      lane: :routine,
      cwd: :app,
      args: %{
        "target" => %{
          type: :string,
          doc: "test files or file:line, space-separated, workspace-root-relative under harness/"
        },
        "tag" => %{type: :string, doc: "run only tests with this tag (--only)"},
        "seed" => %{type: :integer, min: 0, max: 999_999, doc: "the test seed (--seed)"}
      },
      idempotent: true,
      exit_meanings: %{},
      summary:
        "Run the workspace's tests (mix test). The `test` tool reports failures richer; this verb is the shell-shaped form."
    },
    "mix.migrate" => %{
      name: "mix.migrate",
      kind: :effect,
      lane: :routine,
      cwd: :app,
      args: %{
        "env" => %{
          type: :string,
          allowed: ["dev", "test"],
          doc:
            "dev | test: the MIX_ENV (and so the database) to migrate; omit to keep the run's own"
        }
      },
      idempotent: true,
      exit_meanings: %{},
      summary:
        "Run the pending Ecto migrations (mix ecto.migrate), in the dev or test environment — the env is a declared value, not a shell prefix."
    },
    "mix.eval" => %{
      name: "mix.eval",
      kind: :effect,
      lane: :routine,
      cwd: :app,
      args: %{
        "code" => %{type: :string, required: true, doc: "the Elixir expression to evaluate"},
        "no_start" => %{type: :boolean, doc: "true: mix run --no-start (no app boot)"}
      },
      idempotent: false,
      exit_meanings: %{},
      summary:
        "Evaluate one Elixir expression in the app's VM (mix run -e). The catalog's typed escape hatch; an effect-class verb."
    },
    "port.read" => %{
      name: "port.read",
      kind: :observation,
      lane: :routine,
      cwd: :root,
      args: %{
        "verb" => %{
          type: :string,
          allowed: ["ask", "audit", "explain", "show"],
          required: true,
          doc: "the port verb: ask (a CQ's answer), audit (a subject's history), explain, show"
        },
        "positional" => %{
          type: {:list, :raw},
          doc:
            "the verb's positional tokens in order — ask's CQ id; audit's --subject and its address — plain strings, no workspace paths"
        },
        "params" => %{
          type: :string,
          doc: "the JSON parameters object, serialised; the port takes it as the last argument"
        }
      },
      idempotent: true,
      exit_meanings: %{3 => "refused_by_policy", 4 => "not_found"},
      summary:
        "Ask the workspace's port (bin/p2p) a read — one JSON document on stdout; exit 3 is a policy refusal, 4 not found (docs/design/p2p-port-contract.md)."
    },
    "port.act" => %{
      name: "port.act",
      kind: :effect,
      lane: :routine,
      cwd: :root,
      args: %{
        "verb" => %{
          type: :string,
          allowed: ["setup", "import", "request", "approve"],
          required: true,
          doc:
            "the port verb: setup (own schema on the given database), import (the slice), request (an act needing approval), approve"
        },
        "positional" => %{
          type: {:list, :raw},
          doc: "the verb's positional tokens in order — request's rule, approve's request id"
        },
        "params" => %{
          type: :string,
          doc: "the JSON parameters object, serialised; the port takes it as the last argument"
        }
      },
      idempotent: false,
      exit_meanings: %{3 => "refused_by_policy", 4 => "not_found"},
      summary:
        "Act on the workspace's port (bin/p2p) — the candidate's own state, not workspace files; the contract's act verbs (docs/design/p2p-port-contract.md)."
    },
    "fs.ls" => %{
      name: "fs.ls",
      kind: :observation,
      lane: :routine,
      cwd: :root,
      args: %{
        "path" => %{
          type: :path,
          default: ".",
          doc: "the directory to list, workspace-root-relative"
        }
      },
      idempotent: true,
      exit_meanings: %{},
      aliases: %{"paths" => "path"},
      summary: "List a directory. The glob tool finds files by pattern; this lists one directory."
    },
    "fs.rm" => %{
      name: "fs.rm",
      kind: :effect,
      lane: :routine,
      cwd: :root,
      args: %{
        "paths" => %{
          type: {:list, :path},
          required: true,
          doc:
            "the files to delete, workspace-root-relative, literal — no globs, no directories, never .git or .harness"
        }
      },
      idempotent: false,
      exit_meanings: %{},
      summary:
        "Delete the named files (rm). A destructive, effect-class verb: the mission's write scope gates the paths; there is no recursive or force flag, so a tree delete is unrepresentable."
    },
    "fs.grep" => %{
      name: "fs.grep",
      kind: :observation,
      lane: :routine,
      cwd: :root,
      args: %{
        "pattern" => %{type: :string, required: true, doc: "the basic-regex pattern"},
        "paths" => %{
          type: {:list, :path},
          required: true,
          doc: "files or directories to search — literal paths, no globs"
        },
        "recursive" => %{type: :boolean, doc: "true: -r"},
        "line_numbers" => %{type: :boolean, doc: "true: -n"},
        "count" => %{type: :boolean, doc: "true: -c (count matches per file)"},
        "after_context" => %{
          type: :integer,
          min: 1,
          max: 50,
          doc: "lines of trailing context (-A)"
        }
      },
      idempotent: true,
      exit_meanings: %{1 => "no_match"},
      aliases: %{"path" => "paths"},
      summary:
        "Search file contents with grep. The grep tool is the richer form; this verb is the shell-shaped one."
    }
  }

  # `:path` is a single-element shorthand for the list forms' element rule.
  @verb_names Map.keys(@verbs) |> Enum.sort()

  @doc "The catalog's verb names."
  @spec verbs() :: [String.t()]
  def verbs, do: @verb_names

  defp declared(name) do
    case Map.fetch(@verbs, name) do
      {:ok, spec} -> {:ok, struct(__MODULE__, spec)}
      :error -> :error
    end
  end

  @doc """
  The tool target a seed rotation publishes for shell work: the
  intent-level `run` when `:action_catalog` is on (the default since the
  confirming draw, `docs/design/intent-plane.md`; `HARNESS_ACTION_CATALOG=0` turns it off) or the raw `shell`. Read from the
  application config only, never the process environment (the draw 6
  lesson: a bench run legitimately populates the environment; the app's
  own config is the hermetic surface).
  """
  @spec published_shell_tool() :: String.t()
  def published_shell_tool do
    if Application.get_env(:harness, :action_catalog, false),
      do: "Harness.ToolCall.kit_run",
      else: "Harness.ToolCall.kit_shell"
  end

  @doc "Whether the catalog's `run` tool is published in place of raw `shell`."
  @spec published?() :: boolean()
  def published?, do: Application.get_env(:harness, :action_catalog, false)

  @doc "The declared verbs, for tests and for the tool description."
  @spec declarations() :: %{String.t() => t()}
  def declarations do
    Map.new(@verbs, fn {name, spec} -> {name, struct(__MODULE__, spec)} end)
  end

  @doc """
  `{:ok, declaration}` for a catalog verb, or `{:error, message}` whose
  message teaches the contract: the verb names that exist.
  """
  @spec fetch(String.t() | nil) :: {:ok, t()} | {:error, String.t()}
  def fetch(verb) when is_binary(verb) do
    case declared(verb) do
      {:ok, decl} ->
        {:ok, decl}

      :error ->
        {:error,
         "unknown verb #{inspect(verb)} — the catalog declares: #{Enum.join(@verb_names, ", ")}. " <>
           "Declare {verb, params}; anything outside the catalog stays on the raw shell fallback."}
    end
  end

  def fetch(other),
    do:
      {:error,
       "run needs verb as a string — the catalog declares: #{Enum.join(@verb_names, ", ")} (got #{inspect(other)})"}

  @doc "The verb's effect class (`:observation` or `:effect`)."
  @spec effect_class(t() | String.t()) :: kind() | nil
  def effect_class(%__MODULE__{kind: kind}), do: kind
  def effect_class(name) when is_binary(name), do: (d = @verbs[name]) && d[:kind]
  def effect_class(_), do: nil

  # --- argument aliases -------------------------------------------------------

  @doc """
  Reads the verb's DECLARED argument aliases off `params` (string-keyed, as dispatched) and returns
  `{params, applied}`: the params with each applied alias renamed to its canonical argument, and
  `applied`, the renames as `%{"from" => alias, "to" => canonical}` (the run's result echoes them,
  so a journaled call says it was read through an alias and the replay can count it).

  A verb declares its aliases explicitly (`aliases: %{"path" => "paths"}`) and only on
  observation verbs' own arguments; nothing is inferred, and nothing policy-gated or effect-class
  is aliased. An alias is applied only when it is unambiguous:

    * the canonical argument is not also present (two spellings of one argument is a
      contradiction, not a rename);
    * the value converts to the canonical shape WITHOUT guessing: a scalar to a one-element list,
      a one-element list to a scalar, a list to a list, an integer to an integer. A two-element list
      for a single-valued argument converts to nothing: the call stays refused with the teaching error.

  The renamed params are validated exactly as if the model had sent the canonical name: every
  type, range, path rule and policy gate applies unchanged.
  """
  @spec normalize(t(), term()) :: {term(), [%{String.t() => String.t()}]}
  def normalize(%__MODULE__{aliases: aliases} = decl, %{} = params) when map_size(aliases) > 0 do
    {params, applied} =
      aliases
      |> Enum.sort()
      |> Enum.reduce({params, []}, fn {from, to}, {acc, applied} ->
        with {:ok, value} <- Map.fetch(acc, from),
             false <- Map.has_key?(acc, to),
             {:ok, converted} <- convert(decl.args[to].type, value) do
          {acc |> Map.delete(from) |> Map.put(to, converted),
           [%{"from" => from, "to" => to} | applied]}
        else
          _ -> {acc, applied}
        end
      end)

    {params, Enum.reverse(applied)}
  end

  def normalize(_decl, params), do: {params, []}

  defp convert({:list, _}, value) when is_binary(value), do: {:ok, [value]}
  defp convert({:list, _}, [_ | _] = value), do: {:ok, value}
  defp convert(:path, [value]) when is_binary(value), do: {:ok, value}
  defp convert(:path, value) when is_binary(value), do: {:ok, value}
  defp convert(:integer, value) when is_integer(value), do: {:ok, value}
  defp convert(_type, _value), do: :error

  # --- validation -------------------------------------------------------------

  @doc """
  Validates `params` (string-keyed map, as dispatched) against the verb's
  declaration. Returns the cleaned params (defaults applied), or
  `{:error, message}` — and the message teaches the contract: unknown
  fields name the verb's fields; bad values name the allowed values.
  """
  @spec validate(t(), map()) :: {:ok, %{String.t() => term()}} | {:error, String.t()}
  def validate(%__MODULE__{} = decl, params) when is_map(params) do
    known = Map.keys(decl.args)

    with :ok <- check_unknown(decl, params, known),
         {:ok, clean} <- check_fields(decl, params),
         :ok <- verb_rules(decl, clean) do
      {:ok, clean}
    end
  end

  def validate(%__MODULE__{} = decl, other),
    do:
      {:error,
       "#{decl.name}'s params must be an object of the verb's arguments (got #{inspect(other)}); " <>
         "its args: #{fields_doc(decl)}"}

  # Rules a verb carries beyond its fields' types: policy as types, one place.
  defp verb_rules(%__MODULE__{name: "port." <> _} = decl, %{"params" => json}) do
    case Jason.decode(json) do
      {:ok, object} when is_map(object) and not is_struct(object) ->
        :ok

      _ ->
        {:error,
         "#{decl.name}'s params must be one JSON object, serialised (the port takes it as the last argument); got #{inspect(json)}"}
    end
  end

  defp verb_rules(%__MODULE__{name: "fs.rm"} = decl, %{"paths" => paths}) do
    protected =
      Enum.find(paths, fn p ->
        parts = p |> path_file() |> Path.split()
        ".git" in parts or ".harness" in parts or parts in [["."], [""]]
      end)

    if protected do
      {:error,
       "#{decl.name}'s \"paths\": #{inspect(protected)} is repository or harness state — " <>
         "name the files you created; trees and state directories are not deletable through the catalog."}
    else
      :ok
    end
  end

  defp verb_rules(_decl, _clean), do: :ok

  defp check_unknown(decl, params, known) do
    unknown = Map.keys(params) -- known

    if unknown == [] do
      :ok
    else
      name = hd(unknown)

      {:error,
       "#{decl.name} takes no #{inspect(name)} — its args: #{fields_doc(decl)}. " <>
         alias_hint(decl, name) <>
         "Unknown arguments are refused: the catalog's shapes are the contract (policy constraints are types, not flags)."}
    end
  end

  # A declared alias that did not convert says why: the value's shape was not the argument's.
  defp alias_hint(decl, name) do
    case decl.aliases[name] do
      nil ->
        ""

      to ->
        "#{inspect(name)} is read as #{inspect(to)} only when its value has that argument's shape " <>
          "(#{type_name(decl.args[to].type)}, one value for a single-valued argument) — send #{inspect(to)}. "
    end
  end

  defp check_fields(decl, params) do
    Enum.reduce_while(decl.args, {:ok, %{}}, fn {field, spec}, {:ok, acc} ->
      value = Map.get(params, field)

      cond do
        value == nil and spec[:required] ->
          {:halt,
           {:error,
            "#{decl.name} needs #{inspect(field)} — #{Map.get(spec, :doc, "it is required")}. " <>
              "Its args: #{fields_doc(decl)}"}}

        value == nil ->
          {:cont, {:ok, put_default(acc, field, spec)}}

        true ->
          case check_value(decl, field, spec, value) do
            :ok -> {:cont, {:ok, Map.put(acc, field, value)}}
            {:error, msg} -> {:halt, {:error, msg}}
          end
      end
    end)
  end

  defp put_default(acc, field, spec) do
    case Map.get(spec, :default) do
      nil -> acc
      default -> Map.put(acc, field, default)
    end
  end

  defp check_value(decl, field, spec, value) do
    with :ok <- type_ok?(spec.type, value, decl, field),
         :ok <- allowed_ok?(spec[:allowed], value, decl, field),
         :ok <- range_ok?(spec[:min], spec[:max], value, decl, field) do
      :ok
    end
  end

  defp type_ok?(:string, v, _d, _f) when is_binary(v), do: :ok
  defp type_ok?(:boolean, v, _d, _f) when is_boolean(v), do: :ok
  defp type_ok?(:integer, v, _d, _f) when is_integer(v), do: :ok
  defp type_ok?(:branch_name, v, d, f) when is_binary(v), do: branch_name_ok?(v, d, f)
  defp type_ok?({:list, kind}, v, d, f) when is_list(v), do: list_ok?(kind, v, d, f)
  defp type_ok?(:path, v, d, f), do: list_ok?(:path, [v], d, f)
  defp type_ok?(type, v, d, f), do: type_error(d, f, type_name(type), v)

  defp list_ok?(:raw, values, _d, _f) do
    Enum.find_value(values, :ok, fn
      v when is_binary(v) and v != "" -> nil
      v -> {:error, "plain strings, non-empty (got #{inspect(v)})"}
    end)
  end

  defp list_ok?(:path, [], d, f),
    do:
      {:error,
       "#{d.name}'s #{inspect(f)} names at least one path (an empty list declares nothing)."}

  defp list_ok?(kind, values, d, f) do
    Enum.find_value(values, :ok, fn v ->
      case path_ok?(v, kind) do
        :ok -> nil
        msg -> {:error, "#{d.name}'s #{inspect(f)}: " <> msg}
      end
    end)
  end

  defp allowed_ok?(nil, _v, _d, _f), do: :ok

  defp allowed_ok?(allowed, v, d, f) do
    if v in allowed do
      :ok
    else
      {:error,
       "#{d.name}'s #{inspect(f)} must be one of: #{Enum.join(allowed, ", ")} (got #{inspect(v)}). " <>
         "Pass the bare value, without dashes."}
    end
  end

  defp range_ok?(nil, nil, _v, _d, _f), do: :ok
  defp range_ok?(min, max, v, _d, _f) when is_integer(v) and min <= v and v <= max, do: :ok

  defp range_ok?(min, max, v, d, f) do
    {:error,
     "#{d.name}'s #{inspect(f)} must be an integer between #{min} and #{max} (got #{inspect(v)})"}
  end

  # Policy as types: a plain branch name only. The "+" force prefix, the ":"
  # refspec forms (delete, push-to-rename) and every flag are outside the
  # grammar — the verb has no force field to set.
  defp branch_name_ok?(v, _d, _f) do
    if Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9._\/-]*\z/, v) do
      :ok
    else
      {:error,
       "git.push's refspec must be a plain branch name (letters, digits, . _ / -). " <>
         "#{inspect(v)} is unrepresentable in this shape: the catalog carries no force field — " <>
         "force-push is not forbidden, it cannot be declared. Pushes sit on the reserved lane regardless."}
    end
  end

  # Lexical path rules (the fence is still ShellGuard at execution): one
  # workspace-root-relative path, optional trailing ":<line>".
  defp path_ok?(p, _kind) when not is_binary(p), do: "paths are strings (got #{inspect(p)})"
  defp path_ok?("", _kind), do: "paths are non-empty strings"

  defp path_ok?(path, kind) do
    file = path_file(path)

    cond do
      String.contains?(path, ":") and not Regex.match?(~r/:\d+\z/, path) ->
        "#{inspect(path)}: the optional line suffix is \":<digits>\" (e.g. \"harness/test/x_test.exs:12\")"

      String.starts_with?(path, "/") ->
        "#{inspect(path)}: paths are workspace-root-relative — no leading \"/\"."

      String.contains?(file, "..") ->
        "#{inspect(path)}: no \"..\" — paths stay inside the workspace root."

      String.contains?(path, ["*", "?", "["]) ->
        "#{inspect(path)}: no globs — the catalog's paths are literal (use the glob tool for patterns)."

      kind == :app_path and not (file == @app_dir or String.starts_with?(file, @app_dir <> "/")) ->
        "#{inspect(path)}: mix verbs run in the workspace's #{@app_dir}/ app — declare the path " <>
          "workspace-root-relative (under #{@app_dir}/)."

      kind == :app_path and Path.basename(file) == "mix.exs" ->
        "#{inspect(path)}: mix verbs take the files they operate on, not mix.exs."

      true ->
        :ok
    end
  end

  # The path part of a declared path (the optional ":<line>" suffix stripped).
  defp path_file(path) do
    case Regex.run(~r/\A(.+?):\d+\z/, path) do
      [_, file] -> file
      _ -> path
    end
  end

  defp type_error(decl, field, expected, got) do
    {:error,
     "#{decl.name}'s #{inspect(field)} must be #{expected} (got #{inspect(got)}). " <>
       "Its args: #{fields_doc(decl)}"}
  end

  defp type_name(:string), do: "a string"
  defp type_name(:boolean), do: "true or false"
  defp type_name(:integer), do: "an integer"
  defp type_name(:branch_name), do: "a branch-name string"
  defp type_name({:list, :raw}), do: "a list of plain strings"
  defp type_name({:list, _}), do: "a list of path strings"
  defp type_name(:path), do: "a path string"

  defp fields_doc(decl) do
    decl.args
    |> Enum.map(fn {field, spec} ->
      req = if spec[:required], do: " (required)", else: ""

      allowed =
        (is_list(spec[:allowed]) && " — one of: " <> Enum.join(spec[:allowed], ", ")) || ""

      "  #{field}: #{type_name(spec.type)}#{req}#{allowed}"
    end)
    |> Enum.join("; ")
  end

  # --- the pure composer ------------------------------------------------------

  @doc """
  Composes the invocation string for validated params. PURE: the same
  declaration and params yield the same string, every time — no clock, no
  environment, no filesystem. The composition is one plain command (the
  kit's shell takes no pipes, `&&`, globs or substitution); tokens that
  need quoting are shell-quoted so the kit re-splits them to the same
  argv.
  """
  @spec compose(t(), %{String.t() => term()}) :: {:ok, String.t()}
  def compose(%__MODULE__{} = decl, clean) do
    {:ok, decl.name |> tokens(clean) |> Enum.map(&q/1) |> Enum.join(" ")}
  end

  defp tokens("git.status", p), do: ["git", "status"] ++ mode_token(p["mode"])

  defp tokens("git.diff", p),
    do: ["git", "diff"] ++ bool_token(p["stat"], "--stat") ++ sep_paths(p["paths"])

  defp tokens("git.log", p),
    do: ["git", "log", "--oneline", "-" <> Integer.to_string(p["count"])] ++ sep_paths(p["paths"])

  defp tokens("git.clean", p), do: ["git", "clean", "-f", "--"] ++ p["paths"]

  defp tokens("git.commit", p),
    do:
      ["git", "commit"] ++
        bool_token(p["all"], "-a") ++ ["-m", p["message"]] ++ sep_paths(p["paths"])

  defp tokens("git.push", p), do: ["git", "push", p["remote"] || "origin", p["refspec"]]

  defp tokens("mix.format", p),
    do:
      ["mix", "format"] ++
        bool_token(p["check"], "--check-formatted") ++
        Enum.map(p["paths"], &app_rel/1)

  defp tokens("mix.codegen", p),
    do: ["mix", "ash.codegen", p["name"]] ++ bool_token(p["yes"], "--yes")

  defp tokens("mix.compile", p), do: env_tokens(p["env"]) ++ ["mix", "compile"]

  defp tokens("mix.test", p),
    do:
      ["mix", "test"] ++
        test_targets(p["target"]) ++
        seed_token(p["seed"]) ++
        tag_token(p["tag"])

  defp tokens("mix.migrate", p), do: env_tokens(p["env"]) ++ ["mix", "ecto.migrate"]

  # `--` only when a name could be read as a flag: the canonical `rm a b` stays
  # the journaled shape.
  defp tokens("fs.rm", p) do
    dash = if Enum.any?(p["paths"], &String.starts_with?(&1, "-")), do: ["--"], else: []
    ["rm"] ++ dash ++ p["paths"]
  end

  defp tokens("mix.eval", p),
    do: ["mix", "run"] ++ bool_token(p["no_start"], "--no-start") ++ ["-e", p["code"]]

  # The port contract: the verb, its positional tokens, the JSON parameters
  # as the last argument. `bin/p2p` sits at the workspace root (cwd :root).
  defp tokens("port.read", p),
    do: ["bin/p2p", p["verb"]] ++ positional_tokens(p) ++ params_token(p["params"])

  defp tokens("port.act", p),
    do: ["bin/p2p", p["verb"]] ++ positional_tokens(p) ++ params_token(p["params"])

  defp positional_tokens(p), do: p["positional"] || []

  defp params_token(nil), do: []
  defp params_token(json) when is_binary(json), do: [json]

  defp tokens("fs.ls", p), do: (p["path"] in [nil, ".", ""] && ["ls"]) || ["ls", p["path"]]

  defp tokens("fs.grep", p),
    do:
      ["grep"] ++
        bool_token(p["recursive"], "-r") ++
        bool_token(p["line_numbers"], "-n") ++
        bool_token(p["count"], "-c") ++
        after_context(p["after_context"]) ++
        pattern_token(p["pattern"]) ++ p["paths"]

  defp env_tokens(nil), do: []
  defp env_tokens(env), do: ["MIX_ENV=" <> env]

  defp mode_token(nil), do: []
  defp mode_token("short"), do: ["--short"]
  defp mode_token("porcelain"), do: ["--porcelain"]

  defp bool_token(nil, _), do: []
  defp bool_token(false, _), do: []
  defp bool_token(true, flag), do: [flag]

  defp seed_token(nil), do: []
  defp seed_token(n), do: ["--seed", Integer.to_string(n)]

  defp tag_token(nil), do: []
  defp tag_token(tag), do: ["--only", tag]

  defp after_context(nil), do: []
  defp after_context(n), do: ["-A" <> Integer.to_string(n)]

  # Only a leading-dash pattern needs the -e guard.
  defp pattern_token(pattern) when is_binary(pattern) and pattern != "" do
    if String.starts_with?(pattern, "-"), do: ["-e", pattern], else: [pattern]
  end

  defp pattern_token(pattern), do: [pattern]

  # Root-relative declared paths stay as written on the git/fs verbs (they
  # run at the root); the mix verbs run in the app dir, so their paths are
  # composed app-relative.
  defp sep_paths(nil), do: []
  defp sep_paths(paths), do: ["--" | paths]

  defp test_targets(nil), do: []
  defp test_targets(target), do: target |> String.split(" ", trim: true) |> Enum.map(&app_rel/1)

  defp app_rel(@app_dir <> "/" <> rest), do: rest
  defp app_rel(path), do: path

  # Quote only what needs it (readable strings stay readable); Kit.shq
  # single-quotes, and the kit re-splits the composed string to this argv.
  @safe ~r/\A[A-Za-z0-9_@%+=:,\.\/-]+\z/
  defp q(word) do
    if Regex.match?(@safe, word), do: word, else: Kit.shq(word)
  end

  @doc """
  Splits the composed command's leading `NAME=value` words off: `{env, rest}`
  with `env` the `{name, value}` pairs the runner passes as the process
  environment and `rest` the command the fence checks and the shell runs.
  The composer is the only author of such words (`mix.migrate`'s `MIX_ENV`,
  from a two-value enum), so nothing the model types can reach the
  environment.
  """
  @spec split_env(String.t()) :: {[{String.t(), String.t()}], String.t()}
  def split_env(command) when is_binary(command) do
    {words, rest} =
      command
      |> OptionParser.split()
      |> Enum.split_while(&Regex.match?(~r/\A[A-Z_][A-Z0-9_]*=/, &1))

    env =
      Enum.map(words, fn word ->
        [name, value] = String.split(word, "=", parts: 2)
        {name, value}
      end)

    {env, Enum.map_join(rest, " ", &q/1)}
  end

  @doc """
  True for a shell call the catalog makes unnecessary rather than declares: a
  bare `cd <dir>`. The kit shell's `cd` only sets the working directory for
  the NEXT command; every catalog verb pins its own (mix verbs at `harness/`,
  git and fs verbs at the root, all paths workspace-root-relative), so under
  `run` there is no directory state to carry and nothing to declare. Census
  only: reported separately from coverage, and `from_command/2` stays
  `:error` for it.
  """
  @spec obviated?(String.t()) :: boolean()
  def obviated?(command) when is_binary(command) do
    match?(
      ["cd", dir] when dir != "" and binary_part(dir, 0, 1) != "-",
      OptionParser.split(command)
    )
  rescue
    _ -> false
  end

  # --- policy: the mission scope gates the effect classes ---------------------

  # The effect verbs that change files of the workspace. `mix.compile`, `mix.test`, `mix.migrate`
  # and `mix.eval` change none they declare.
  @changes_files ~w(git.clean git.commit mix.format mix.codegen fs.rm)

  @doc """
  The policy gate over a validated declaration: `:ok`, or a teaching
  error. `scope` is the files the run may change (`Harness.Mission.PathScope`):
  `nil` for the whole workspace, or the mission's approved globs. The
  reserved lane is never auto-approved; the paths a file-changing verb
  declares must be inside the scope, and under a scope of none it does not
  run at all. Every other verb runs free.
  """
  @spec authorize(t(), %{String.t() => term()}, PathScope.t()) :: :ok | {:error, String.t()}
  def authorize(%__MODULE__{lane: :reserved} = decl, _clean, _scope) do
    {:error,
     "#{decl.name} is on the reserved lane — the catalog auto-approves no push. " <>
       "Pushes route to the person gate (owner involvement): a mission whose approved policy " <>
       "moves the lane may run it; nothing in this workspace does. The mission scope gates the reserved effects."}
  end

  def authorize(%__MODULE__{name: name} = decl, clean, scope) when name in @changes_files do
    # With no path named the verb works on the whole tree, which a scope of none refuses.
    paths = if scope == [], do: ["."], else: scoped_paths(decl, clean)

    with {:error, {:out_of_scope, message}} <- PathScope.check(scope, paths),
         do: {:error, "#{name}: #{message}"}
  end

  def authorize(%__MODULE__{}, _clean, _scope), do: :ok

  # The declared paths a scope check applies to (root-relative).
  defp scoped_paths(%__MODULE__{cwd: :app}, clean) do
    for path <- clean["paths"] || [], do: Path.join(@app_dir, path |> path_file() |> app_rel())
  end

  defp scoped_paths(%__MODULE__{}, clean), do: clean["paths"] || []

  # --- the census projection ---------------------------------------------------

  @doc """
  Projects one journaled shell command (run at the kit shell's recorded
  `cwd`) onto the catalog: `{:ok, verb, params}` when the catalog can
  declare the call — the same verb and params whose composition the kit
  re-splits to the command's argv — or `:error` when the shape is outside
  the catalog (a gap signal, not a failure). PURE: the replay runs it with
  no workspace and no model call.

  Mix verbs take the census's app-relative paths and re-anchor them at the
  root (cwd `harness`); git and fs verbs' paths re-anchor cwd-relative to
  the root the same way.
  """
  @spec from_command(String.t(), String.t()) :: {:ok, String.t(), map()} | :error
  def from_command(command, cwd \\ ".") when is_binary(command) do
    case OptionParser.split(command) do
      argv when is_list(argv) -> project(argv, normalize_cwd(cwd))
      _ -> :error
    end
  rescue
    _ -> :error
  end

  defp normalize_cwd(cwd) do
    cond do
      cwd in [nil, "", "."] -> :root
      cwd == @app_dir -> :app
      true -> {:other, cwd}
    end
  end

  # git.* --------------------------------------------------------------------

  defp project(["git", sub | rest], where)
       when sub in ["status", "diff", "log", "clean", "commit"] do
    case git_params(sub, rest, where) do
      {:ok, params} -> {:ok, "git." <> sub, params}
      :error -> :error
    end
  end

  # mix.* --------------------------------------------------------------------

  defp project(["mix", "format" | rest], :app), do: mix_format(rest)
  defp project(["mix", "format" | _], _), do: :error

  defp project(["mix", "ash.codegen", name | rest], :app) do
    if rest == [] or rest == ["--yes"] do
      {:ok, "mix.codegen", %{"name" => name} |> when_true(rest != [], "yes")}
    else
      :error
    end
  end

  defp project(["mix", "ash.codegen" | _], _), do: :error

  defp project(["mix", "test" | rest], :app), do: mix_test(rest)
  defp project(["mix", "test" | _], _), do: :error

  defp project(["mix", "run" | rest], :app), do: mix_run(rest)
  defp project(["mix", "run" | _], _), do: :error

  # fs.* ---------------------------------------------------------------------

  # The migration, with or without the MIX_ENV prefix the shell path refused.
  # A migration takes no paths, so the intent is the same from either
  # directory: `run` pins the app dir.
  defp project(["MIX_ENV=" <> env, "mix", "ecto.migrate"], _) when env in ["dev", "test"],
    do: {:ok, "mix.migrate", %{"env" => env}}

  defp project(["mix", "ecto.migrate"], _), do: {:ok, "mix.migrate", %{}}

  defp project(["rm" | paths], where) when paths != [] do
    if Enum.any?(paths, &String.starts_with?(&1, "-")) do
      :error
    else
      params = %{"paths" => Enum.map(paths, &root_rel(&1, where))}

      with {:ok, decl} <- fetch("fs.rm"),
           {:ok, _} <- validate(decl, params) do
        {:ok, "fs.rm", params}
      else
        _ -> :error
      end
    end
  end

  defp project(["ls"], _), do: {:ok, "fs.ls", %{}}

  defp project(["ls", path], where) do
    root = root_rel(path, where)

    with {:ok, decl} <- fetch("fs.ls"),
         {:ok, _} <- validate(decl, %{"path" => root}) do
      {:ok, "fs.ls", %{"path" => root}}
    else
      _ -> :error
    end
  end

  defp project(["ls" | _], _), do: :error

  defp project(["grep" | rest], where), do: grep(rest, where)

  defp project(_, _), do: :error

  # -- the verb parsers --------------------------------------------------------

  defp git_params("status", rest, _where) do
    case rest do
      [] -> {:ok, %{}}
      ["--short"] -> {:ok, %{"mode" => "short"}}
      ["--porcelain"] -> {:ok, %{"mode" => "porcelain"}}
      _ -> :error
    end
  end

  defp git_params("diff", rest, where) do
    {flags, paths0} = Enum.split_while(rest, &(&1 != "--"))
    paths1 = paths0 |> Enum.reject(&(&1 == "--"))
    stat = "--stat" in flags
    unknown = Enum.reject(flags, &(&1 in ["--stat"]))
    dangling = Enum.any?(paths1, &String.starts_with?(&1, "-"))
    paths = Enum.map(paths1, &root_rel(&1, where))

    cond do
      unknown != [] ->
        :error

      dangling ->
        :error

      true ->
        {:ok,
         %{}
         |> when_true(stat, "stat")
         |> when_true(paths != [], "paths", paths)}
    end
  end

  defp git_params("log", rest, where) do
    case rest do
      ["--oneline", "-" <> n | tail] when n != "" ->
        with {count, ""} <- Integer.parse(n),
             {:ok, paths} <- log_paths(tail, where) do
          {:ok, %{"count" => count} |> when_true(paths != [], "paths", paths)}
        else
          _ -> :error
        end

      _ ->
        :error
    end
  end

  # The census typed it both ways (`git clean -f p` and `git clean -f -- p`);
  # the composer's canonical form carries --.
  defp git_params("clean", ["-f" | rest], where), do: clean_paths(rest, where)
  defp git_params("clean", _, _), do: :error

  defp git_params("commit", _rest, _where), do: :error

  defp clean_paths(["--" | paths], where) when paths != [],
    do: {:ok, %{"paths" => Enum.map(paths, &root_rel(&1, where))}}

  defp clean_paths(paths, where) when paths != [] do
    if Enum.any?(paths, &String.starts_with?(&1, "-")) do
      :error
    else
      {:ok, %{"paths" => Enum.map(paths, &root_rel(&1, where))}}
    end
  end

  defp clean_paths(_, _), do: :error

  defp log_paths([], _where), do: {:ok, []}

  defp log_paths(["--" | paths], where) when paths != [],
    do: {:ok, Enum.map(paths, &root_rel(&1, where))}

  defp log_paths(_, _), do: :error

  defp mix_format(rest) do
    {flags, paths} = split_flags(rest)

    cond do
      flags not in [[], ["--check-formatted"]] ->
        :error

      paths == [] ->
        :error

      true ->
        {:ok, "mix.format",
         %{"paths" => Enum.map(paths, &root_rel_app/1)}
         |> when_true(flags != [], "check")}
    end
  end

  defp mix_test(rest) do
    {vals, flags, paths} = classify(rest, value_flags: ["--seed", "--only"])

    cond do
      unknown_flag?(flags, ["--seed", "--only"]) or vals[:missing] ->
        :error

      paths == [] ->
        :error

      true ->
        seed = parse_int(vals["--seed"])

        params =
          %{"target" => paths |> Enum.map(&root_rel_app/1) |> Enum.join(" ")}
          |> when_true(seed != nil, "seed", seed)
          |> when_true(is_binary(vals["--only"]), "tag", vals["--only"])

        {:ok, "mix.test", params}
    end
  end

  defp mix_run(rest) do
    no_start = "--no-start" in rest
    {vals, flags, extra} = classify(Enum.reject(rest, &(&1 == "--no-start")), value_flags: ["-e"])

    cond do
      flags != [] ->
        :error

      vals[:missing] ->
        :error

      extra != [] ->
        :error

      is_binary(vals["-e"]) ->
        {:ok, "mix.eval", %{"code" => vals["-e"]} |> when_true(no_start, "no_start")}

      true ->
        :error
    end
  end

  defp grep(rest, where) do
    {vals, flags, args} = classify(rest, value_flags: ["-A"])
    flags = expand_short(flags)
    flags = List.delete(flags, "-e")

    after_ctx =
      case vals["-A"] do
        nil -> attached_a(flags)
        n -> n
      end

    flags = Enum.reject(flags, &(&1 == "-A" or Regex.match?(~r/\A-A\d+\z/, &1)))

    cond do
      Enum.reject(flags, &(&1 in ["-r", "-n", "-c", "--"])) != [] ->
        :error

      length(args) < 2 ->
        :error

      after_ctx != nil and not Regex.match?(~r/\A\d+\z/, after_ctx) ->
        :error

      true ->
        [pattern | paths] = args

        params =
          %{"pattern" => pattern, "paths" => Enum.map(paths, &root_rel(&1, where))}
          |> when_true("-r" in flags, "recursive")
          |> when_true("-n" in flags, "line_numbers")
          |> when_true("-c" in flags, "count")

        params =
          if after_ctx,
            do: Map.put(params, "after_context", String.to_integer(after_ctx)),
            else: params

        with {:ok, decl} <- fetch("fs.grep"),
             {:ok, _} <- validate(decl, params) do
          {:ok, "fs.grep", params}
        else
          _ -> :error
        end
    end
  end

  # -rn / -nc: combined short flags expand; anything else passes through.
  defp expand_short(flags) do
    Enum.flat_map(flags, fn
      "-" <> letters when letters != "" -> split_short_flags(letters)
      flag -> [flag]
    end)
  end

  # A run of lowercase short flags splits into its letters ("-rn" -> -r -n);
  # anything else ("--stat", "-A4") passes whole.
  defp split_short_flags(letters) do
    if Regex.match?(~r/\A[a-z]+\z/, letters) do
      Enum.map(String.graphemes(letters), &("-" <> &1))
    else
      ["-" <> letters]
    end
  end

  defp attached_a(flags) do
    Enum.find_value(flags, nil, fn
      "-A" <> n when n != "" -> n
      _ -> nil
    end)
  end

  # Flags anywhere, values for the declared value-flags, paths the rest.
  # `vals[:missing]` marks a value-flag whose value never came.
  defp classify(items, opts, vals \\ %{}, flags \\ [], paths \\ [])

  defp classify([], _opts, vals, flags, paths),
    do: {vals, Enum.reverse(flags), Enum.reverse(paths)}

  defp classify([item | rest], opts, vals, flags, paths) do
    value_flags = opts[:value_flags]

    cond do
      item == "--" and value_flags == ["-A"] ->
        classify(rest, opts, vals, ["--" | flags], paths)

      item in value_flags ->
        case rest do
          [value | rest2] = _ ->
            if String.starts_with?(value, "-") do
              classify(rest2, opts, Map.put(vals, item, nil) |> missing(), flags, paths)
            else
              classify(rest2, opts, Map.put(vals, item, value), flags, paths)
            end

          [] ->
            classify([], opts, Map.put(vals, item, nil) |> missing(), flags, paths)
        end

      String.starts_with?(item, "-") ->
        classify(rest, opts, vals, [item | flags], paths)

      true ->
        classify(rest, opts, vals, flags, [item | paths])
    end
  end

  defp missing(vals), do: Map.put(vals, :missing, true)

  defp parse_int(nil), do: nil
  defp parse_int(v) when is_integer(v), do: v

  defp parse_int(v) when is_binary(v) do
    case Integer.parse(v) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp unknown_flag?(flags, known) do
    Enum.any?(flags, &(not (&1 in known or &1 == "--")))
  end

  defp split_flags(items) do
    {flags, rest} = Enum.split_while(items, &String.starts_with?(&1, "-"))
    {Enum.reject(flags, &(&1 == "--")), rest}
  end

  defp when_true(map, condition, key, value \\ true) do
    if condition, do: Map.put(map, key, value), else: map
  end

  # cwd-relative path -> workspace-root-relative
  defp root_rel(path, :root), do: path
  defp root_rel(path, :app), do: Path.join(@app_dir, path)
  defp root_rel(path, {:other, _}), do: path

  defp root_rel_app(path), do: root_rel(path, :app)
end
