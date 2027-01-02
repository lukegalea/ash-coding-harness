defmodule Harness.Mission.Catalogue do
  @moduledoc """
  The coding mission catalogue: every bench ticket as an acceptance item whose
  criteria are agent-run observations (`AshAcceptance.AgentRun.Criterion`), so a
  run under the mission is judged by the same checks the A/B evaluator applies.

  It replaces the old per-mission `contract.exs` files. The tickets stay where
  the bench reads them (`missions/<set>/tickets/*.md`); this module derives:

  | Ticket has | Criterion | Observation |
  |---|---|---|
  | an `expect:` list | `<item>/AC-answer` | `locator`: the answer includes every expected text |
  | a check script (`check:` or `checks/<prefix>.exs`) | `<item>/AC-check` | `probe` over the check `ticket-check` |
  | a code ticket (any id but `l`/`t`) | `<item>/AC-suite` | `test` over the check `suite`, at least one test |
  | a code ticket | `<item>/AC-scope` | `footprint`: changes only under `harness/lib`, `harness/test`, `harness/priv`, `harness/config` |
  | a question (an `l`/`t` id) | `<item>/AC-read-only` | `footprint`: no file changed |

  A ticket is a question when its id starts with `l` or `t` and a digit (`l1-...`, `t2-...`);
  every other id (`f`, `r`, `h`, and any prefix added later) is a code ticket. Classifying by
  the code prefixes instead (the old `^[rf]\d`) made the replay tickets (`h1`...) questions:
  their correct fix then failed `AC-read-only` ("No file changed") on every run, a criterion no
  honest run can meet, and runs that learned how the check reads the worktree hid their change
  from git to satisfy it (`Harness.Mission.Checks.changes/2` now defeats that).

  Every criterion is decided by its facts: each observation is a deterministic
  code kind over what the run recorded, so the done-condition never asks a judge
  for one, and the bench and CI need none. This is what ash_acceptance's
  `deterministic true` promises for a criterion declared in its DSL; an agent-run
  criterion keeps the promise by construction (the catalogue test holds it).

  The checks behind `probe`/`test` are run by `Harness.Mission.Checks` outside
  the agent's tools (`checks/1` says how). The envelope keeps the old contract
  budgets: `tokens` → `max_prompt_tokens`, `steps` → `max_tool_calls`,
  `wall_ms` → `deadline` (seconds).

  This catalogue is the private tooling half of missions; the mechanism
  (`AshAgent.Mission`, the done-condition, the observation kinds) is public.
  """

  alias AshAcceptance.AgentRun
  alias AshAcceptance.AgentRun.Criterion

  @root Path.expand("../../../missions", __DIR__)

  # The old contract budgets, per mission set.
  @sets %{
    "m0-locator" => %{
      goal:
        "Answer the locator tickets in tickets/ correctly. Ground every answer in what the " <>
          "harness code actually declares (use the describe/search/context tools — do not guess " <>
          "from your prior knowledge of this codebase). Cite the module and function in each " <>
          "answer.",
      budget: %{tokens: 300_000, wall_ms: 1_800_000, steps: 60}
    },
    "m1-ash-bench" => %{
      goal:
        "Complete the ticket in the current checkout. Ground every answer or edit in what " <>
          "the code actually declares. Run the relevant tests after any edit. Do not commit, " <>
          "push, or change files outside the ticket. Never run database drop/reset commands. " <>
          "When finished, state what you changed and how you verified it.",
      budget: %{tokens: 3_000_000, wall_ms: 2_700_000, steps: 60}
    }
  }

  @code_scope ["harness/lib/**", "harness/test/**", "harness/priv/**", "harness/config/**"]

  @doc """
  The catalogue's root directory (the mission sets): this checkout's
  `missions/`, or `config :harness, :catalogue_root` when set. The bench sets
  it to the pristine checkout's `missions/`, so a run's check scripts are the
  ones the evaluator runs, never a copy inside the worktree the agent edits.
  """
  @spec root() :: String.t()
  def root, do: Application.get_env(:harness, :catalogue_root) || @root

  @doc "Every item key: `<set>/<ticket id>`."
  @spec keys() :: [String.t()]
  def keys do
    for set <- Enum.sort(Map.keys(@sets)),
        file <-
          root() |> Path.join(set) |> Path.join("tickets/*.md") |> Path.wildcard() |> Enum.sort(),
        do: "#{set}/#{Path.basename(file, ".md")}"
  end

  @doc """
  The item `key` (`<set>/<ticket id>`): `goal_item`, `goal_version`, `goal`
  (the prose the run gets), `prompt` (the ticket's), `criteria`, `criteria_lock`,
  the envelope meters, `write_scope` and `checks`. `{:error, reason}` for an
  unknown key.
  """
  @spec item(String.t()) :: {:ok, map()} | {:error, String.t()}
  def item(key) do
    with [set, ticket] <- String.split(key, "/", parts: 2),
         %{} = meta <- @sets[set],
         path = Path.join([root(), set, "tickets", ticket <> ".md"]),
         {:ok, content} <- File.read(path) do
      parsed = parse_ticket(content)
      check = check_script(set, ticket, parsed)
      criteria = criteria(key, ticket, parsed, check)

      {:ok,
       %{
         goal_item: key,
         goal_version: 1,
         goal: meta.goal,
         prompt: parsed.prompt,
         criteria: criteria,
         criteria_lock: criteria_lock(criteria),
         max_prompt_tokens: meta.budget.tokens,
         max_tool_calls: meta.budget.steps,
         deadline: div(meta.budget.wall_ms, 1000),
         write_scope: %{"paths" => if(code?(ticket), do: @code_scope, else: [])},
         checks: checks(ticket, check)
       }}
    else
      _ -> {:error, "no catalogue item #{inspect(key)}"}
    end
  end

  @doc """
  The digest of `criteria`'s lock entries: the SHA-256 of the canonical JSON
  `{"format": 1, "criteria": {id: {"version", "hash", "status"}}}`, the
  `AshAcceptance.Lock` entry shape, with each hash `Criterion.hash/1`.
  """
  @spec criteria_lock([map()]) :: String.t()
  def criteria_lock(criteria) do
    entries =
      Map.new(criteria, fn c ->
        c = Criterion.normalize(c)
        {c["id"], %{"version" => c["version"], "hash" => Criterion.hash(c), "status" => "active"}}
      end)

    %{"format" => 1, "criteria" => entries}
    |> AgentRun.canonical()
    |> AshAcceptance.Evidence.Atom.sha256()
  end

  @doc """
  The checks `criteria` read, from `specs` (an item's `checks`): those named by an
  observation's `check`, and every one of a kind an observation reads without
  naming one.
  """
  @spec checks_for([map()], [map()]) :: [map()]
  def checks_for(specs, criteria) do
    observations =
      for c <- criteria, o <- List.wrap(Criterion.normalize(c)["observe"]), do: o

    named = for o <- observations, is_binary(o["check"]), into: MapSet.new(), do: o["check"]

    kinds =
      for o <- observations,
          o["type"] in ~w(compile test exunit probe),
          is_nil(o["check"]),
          into: MapSet.new(),
          do: o["type"]

    Enum.filter(specs, &(MapSet.member?(named, &1["id"]) or MapSet.member?(kinds, &1["kind"])))
  end

  @doc """
  The check specs an ad-hoc mission's criteria carry: an observation with a `command` names the
  check it reads (`check`) and the command that makes it, so the command is part of the approved,
  locked criterion (`Harness.Drive.Task`). An observation with a `sandbox` map (`check`, and
  `deadline_s` when given) names a sandbox check the same way. Run as `command` and `sandbox`
  checks (`Harness.Mission.Checks`).
  """
  @spec checks_from_criteria([map()]) :: [map()]
  def checks_from_criteria(criteria) do
    observations = for c <- criteria, o <- List.wrap(Criterion.normalize(c)["observe"]), do: o

    commands =
      for o <- observations,
          is_binary(o["command"]) and is_binary(o["check"]),
          do: command_spec(o)

    sandboxes =
      for o <- observations,
          is_binary(o["check"]),
          %{} = sandbox <- [o["sandbox"]],
          check = sandbox["check"],
          is_binary(check) and check != "" do
        spec = %{"id" => o["check"], "kind" => "sandbox", "check" => check}

        case sandbox["deadline_s"] do
          n when is_integer(n) -> Map.put(spec, "deadline_s", n)
          _ -> spec
        end
      end

    commands ++ sandboxes ++ exunit_specs(observations)
  end

  # The ExUnit check specs criteria carry: an `exunit` observation names a
  # committed test (`file::test name`) or an `ac` tag and its suite. A check
  # named by the observation keeps that id; otherwise the id is derived from the
  # suite and the test file or ac value, and one run serves all observations of
  # the same file (its envelope carries every test in the file).
  defp exunit_specs(observations) do
    specs =
      observations
      |> Enum.filter(fn o -> o["type"] == "exunit" end)
      |> Enum.map(&exunit_spec/1)
      |> Enum.reject(&is_nil/1)

    specs
    |> Enum.map(& &1["id"])
    |> Enum.uniq()
    |> Enum.map(fn id ->
      group = Enum.filter(specs, &(&1["id"] == id))
      Enum.find(group, &is_binary(&1["file"])) || hd(group)
    end)
  end

  defp exunit_spec(o) do
    suite = o["suite"]
    test_ref = o["test"]
    ac = o["ac"]
    named_test = is_binary(test_ref) and test_ref != ""
    named_ac = is_binary(ac) and ac != ""

    cond do
      not (is_binary(suite) and suite != "") ->
        nil

      named_test and not named_ac ->
        case String.split(test_ref, "::", parts: 2) do
          [file, name] when file != "" and name != "" ->
            id = check_id(o) || exunit_id(suite, file, nil)

            %{
              "id" => id,
              "kind" => "exunit",
              "suite" => suite,
              "test" => test_ref,
              "file" => file
            }
            |> with_check_env(o)

          _other ->
            nil
        end

      named_ac and not named_test ->
        id = check_id(o) || exunit_id(suite, nil, ac)

        %{"id" => id, "kind" => "exunit", "suite" => suite, "ac" => ac}
        |> with_check_env(o)

      true ->
        nil
    end
  end

  defp check_id(o) do
    check = o["check"]
    if is_binary(check) and check != "", do: check
  end

  defp with_check_env(spec, o) do
    case o["env"] do
      names when is_list(names) and names != [] -> Map.put(spec, "env", names)
      _ -> spec
    end
  end

  defp exunit_id(suite, file, ac) do
    slug = fn value ->
      value
      |> to_string()
      |> String.replace(~r/[^A-Za-z0-9]+/, "_")
      |> String.trim("_")
    end

    "exunit-" <> slug.(suite) <> "-" <> slug.(file || "ac_" <> to_string(ac))
  end

  # A command check spec; an observation's `env` names (a task's declared variables,
  # `Harness.Drive.Task`) ride along so the check's child receives them.
  defp command_spec(o) do
    spec = %{"id" => o["check"], "kind" => "command", "command" => o["command"]}

    case o["env"] do
      names when is_list(names) and names != [] -> Map.put(spec, "env", names)
      _ -> spec
    end
  end

  @neutral_answer_wording "The answer responds completely to the ticket's question."

  @doc "The neutral wording shown to an agent for a locator (answer) criterion."
  @spec neutral_answer_wording() :: String.t()
  def neutral_answer_wording, do: @neutral_answer_wording

  @doc """
  The observations of `criterion` that carry expected text (`expected` or
  `matches`), or are a locator observation: the ones whose text must not be
  shown to an agent (answer criteria, whatever their observation type says).
  Each is `%{"type", "index", "expected", "matches"}`.
  """
  @spec sensitive_observations(map()) :: [map()]
  def sensitive_observations(criterion) when is_map(criterion) do
    c = Criterion.normalize(criterion)

    direct =
      if Map.has_key?(c, "expected") or Map.has_key?(c, "matches"),
        do: [
          %{
            "type" => c["type"],
            "index" => nil,
            "expected" => List.wrap(c["expected"]),
            "matches" => c["matches"]
          }
        ],
        else: []

    observed =
      c
      |> Map.get("observe")
      |> List.wrap()
      |> Enum.with_index()
      |> Enum.flat_map(fn {o, index} ->
        if is_map(o) and
             (o["type"] == "locator" or Map.has_key?(o, "expected") or
                Map.has_key?(o, "matches")) do
          [
            %{
              "type" => o["type"],
              "index" => index,
              "expected" => List.wrap(o["expected"]),
              "matches" => o["matches"]
            }
          ]
        else
          []
        end
      end)

    direct ++ observed
  end

  def sensitive_observations(_), do: []

  @doc """
  Whether `criterion` is the read-only mark: its id ends in `AC-read-only` (a
  footprint of at most zero files).
  """
  @spec read_only_criterion?(map()) :: boolean()
  def read_only_criterion?(criterion) do
    criterion = Criterion.normalize(criterion)
    is_binary(criterion["id"]) and String.ends_with?(criterion["id"], "/AC-read-only")
  end

  @doc """
  Whether a mission or item is a read-only question: one of its criteria is
  `AC-read-only` (a footprint of at most zero files). A read-only question may
  also carry answer or check criteria; every child of a split read-only item
  carries the mark.
  """
  @spec read_only_mission?(map() | nil) :: boolean()
  def read_only_mission?(%{criteria: criteria}) when is_list(criteria) do
    Enum.any?(criteria, &read_only_criterion?/1)
  end

  def read_only_mission?(_other), do: false

  @doc "Whether `criterion` has an observation that carries expected text (an answer criterion)."
  @spec locator_criterion?(map()) :: boolean()
  def locator_criterion?(criterion), do: sensitive_observations(criterion) != []

  @self_check_clauses [
    check_each: "Before you finish, check your work against each acceptance criterion below.",
    keep_working_or_finish:
      "If one is not met yet, keep working on it; if they all are, give your final answer again, unchanged or corrected.",
    judged_by_hidden_checks:
      "Your answer is judged against these criteria by checks you cannot run or see."
  ]

  @doc "The self-check clause vocabulary, in the order the renderer sends them."
  @spec self_check_clauses() :: [atom()]
  def self_check_clauses, do: Keyword.keys(@self_check_clauses)

  @doc """
  The self-check turn's text: the criteria's wording, for the run to check its
  work against before its answer is judged.

  `clauses` selects which instruction sentences appear, in their declared order.
  The default is all three — the prompt as written. An unknown clause raises
  `ArgumentError`.
  """
  @spec self_check_prompt([map()], [atom()]) :: String.t() | nil
  def self_check_prompt(criteria, clauses \\ Keyword.keys(@self_check_clauses))

  def self_check_prompt([], _clauses), do: nil

  def self_check_prompt(criteria, clauses) do
    unknown = Enum.reject(clauses, &Keyword.has_key?(@self_check_clauses, &1))

    if unknown != [] do
      raise ArgumentError,
            "unknown self-check clause(s) #{inspect(unknown)} — valid: " <>
              "#{inspect(Keyword.keys(@self_check_clauses))}"
    end

    lines =
      Enum.map_join(criteria, "\n", fn c ->
        c = Criterion.normalize(c)
        wording = if locator_criterion?(c), do: @neutral_answer_wording, else: c["wording"]
        "- #{c["id"]}: #{wording}"
      end)

    instructions =
      @self_check_clauses
      |> Enum.filter(fn {name, _text} -> name in clauses end)
      |> Enum.map_join(" ", &elem(&1, 1))

    if instructions == "",
      do: "#{lines}\n",
      else: "#{instructions}\n\n#{lines}\n"
  end

  # --- tickets -------------------------------------------------------------

  @doc false
  # The ticket format the bench reads (priv/bench/run_bench.exs): `prompt:` with
  # indented lines, an `expect:` list of quoted strings, `setup:`/`check:` keys.
  def parse_ticket(content) do
    {prompt, expects, kv, _mode} =
      content
      |> String.split(~r/\r?\n/)
      |> Enum.reduce({[], [], %{}, :none}, fn line, {prompt, expects, kv, mode} ->
        trimmed = String.trim(line)

        cond do
          trimmed == "prompt:" ->
            {prompt, expects, kv, :prompt}

          trimmed == "expect:" ->
            {prompt, expects, kv, :expect}

          mode == :prompt and trimmed == "" ->
            {prompt, expects, kv, :prompt}

          mode == :prompt and String.match?(line, ~r/^\s+\S/) ->
            {prompt ++ [trimmed], expects, kv, :prompt}

          mode == :expect and String.starts_with?(trimmed, "- ") ->
            text = trimmed |> String.trim_leading("- ") |> String.trim() |> String.trim("\"")
            {prompt, expects ++ [text], kv, :expect}

          String.match?(trimmed, ~r/^(setup|check):/) ->
            [k, v] = String.split(trimmed, ":", parts: 2)
            {prompt, expects, Map.put(kv, k, String.trim(v)), :none}

          true ->
            {prompt, expects, kv, if(mode == :prompt, do: :none, else: mode)}
        end
      end)

    %{prompt: Enum.join(prompt, "\n"), expect: expects, setup: kv["setup"], check: kv["check"]}
  end

  defp check_script(set, ticket, parsed), do: check_path(Path.join(root(), set), ticket, parsed)

  @doc """
  The check script of `ticket` in the mission directory `dir` (absolute), or `nil`.

  This is the ONE rule for finding a ticket's check, used by the catalogue (the
  mission's `AC-check` probe) and by the A/B evaluator (`priv/bench/evaluate.exs`), so
  the two cannot score a ticket by different checks. A `check:` line names the script
  (relative to `dir`); with no `check:` line, `checks/<prefix>.exs` is the check when
  that file exists (`f1-note-priority` -> `checks/f1.exs`); `check: suite` declares that
  the ticket has no script and the full suite (with the fixture's failing test) is its
  only check.
  """
  @spec check_path(String.t(), String.t(), map()) :: String.t() | nil
  def check_path(dir, ticket, parsed) do
    prefix = ticket |> String.split("-") |> hd()

    rel =
      case parsed.check do
        "suite" ->
          nil

        nil ->
          if File.exists?(Path.join([dir, "checks", prefix <> ".exs"])),
            do: "checks/#{prefix}.exs"

        rel ->
          rel
      end

    rel && Path.join(dir, rel)
  end

  @doc "Whether the ticket declares `check: suite` (the suite is its only check, on purpose)."
  @spec suite_only?(map()) :: boolean()
  def suite_only?(parsed), do: parsed.check == "suite"

  @doc """
  Whether a code ticket (`r*`/`f*`) is scored by nothing but the suite by accident: it has
  neither a check script nor `check: suite`. Such a ticket passes on a change that does
  nothing, so the evaluator refuses it.
  """
  @spec undeclared_check?(String.t(), String.t(), map()) :: boolean()
  def undeclared_check?(dir, ticket, parsed),
    do: code?(ticket) and check_path(dir, ticket, parsed) == nil and not suite_only?(parsed)

  @doc """
  Whether `ticket` (an id such as `h2-exit-code`) asks a question: an `l` or `t` id. A question is
  answered, not coded, so its footprint must be empty and no suite applies.
  """
  @spec question?(String.t()) :: boolean()
  def question?(ticket), do: String.match?(ticket, ~r/^[lt]\d/)

  @doc """
  Whether `ticket` is a code ticket: every id that is not a question. This is the ONE rule for
  both the mission (`AC-suite`, `AC-scope`, a write scope) and the A/B evaluator (the suite runs,
  a ticket with no check must declare `check: suite`), so the two classify a ticket alike.
  """
  @spec code?(String.t()) :: boolean()
  def code?(ticket), do: not question?(ticket)

  defp criteria(key, ticket, parsed, check) do
    [
      parsed.expect != [] &&
        criterion(
          key,
          "AC-answer",
          @neutral_answer_wording,
          [
            %{"type" => "locator", "expected" => parsed.expect}
          ],
          2
        ),
      check &&
        criterion(key, "AC-check", "The ticket's check script passes on the result.", [
          %{"type" => "probe", "check" => "ticket-check", "withhold_output" => true}
        ]),
      code?(ticket) &&
        criterion(key, "AC-suite", "The test suite passes on the result.", [
          %{"type" => "test", "check" => "suite", "min_tests" => 1}
        ]),
      code?(ticket) &&
        criterion(key, "AC-scope", "Only application code, tests and priv files changed.", [
          %{"type" => "footprint", "within" => @code_scope}
        ]),
      not code?(ticket) &&
        criterion(key, "AC-read-only", "No file changed: the ticket is a question.", [
          %{"type" => "footprint", "max_files" => 0}
        ])
    ]
    |> Enum.filter(&is_map/1)
  end

  defp criterion(key, ac, wording, observe, version \\ 1),
    do: %{
      "id" => "#{key}/#{ac}",
      "version" => version,
      "item" => key,
      "wording" => wording,
      "observe" => observe
    }

  defp checks(ticket, check) do
    [
      check &&
        %{
          "id" => "ticket-check",
          "kind" => "probe",
          "script" => check,
          "db" => true,
          "hidden" => true
        },
      code?(ticket) && %{"id" => "suite", "kind" => "test", "argv" => []}
    ]
    |> Enum.filter(&is_map/1)
  end
end
