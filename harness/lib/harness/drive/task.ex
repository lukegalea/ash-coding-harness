defmodule Harness.Drive.Task do
  @moduledoc """
  A task a person or an orchestrating agent hands the harness: a front matter, then the goal in
  prose.

      ---
      title: Count a note's replies
      test: mix test test/notes
      scope:
        - lib/**
        - test/**
      model: qwen38-27b
      ---
      Add a `reply_count` calculation to `Note` ...

  Keys:

    * `test`: the command that must exit 0 on the result (run outside the agent's tools).
    * `scope`: path globs the run may change; a change outside them fails the footprint criterion.
    * `read_only`: `true` for a question; no file may change, and `test`/`scope` are not needed.
    * `model`: optional. The runtime runs one model (`HARNESS_MODEL_KEY`, chosen when it boots, a
      cloud model only with its approval variable). A task that names another is refused.
    * `title`: optional, shown in listings.
    * `kind`: `code` (the default) or `ontology`, a task that models a dataset. An ontology task
      changes files, so it is never `read_only`, and it needs `data`.
    * `data`: a directory the run reads and never changes, as two fields, `path` (where it is
      staged in the checkout, relative, outside every `scope` glob and ignored by git) and
      `digest` (`sha256:` and 64 lowercase hex digits, `Harness.Drive.Data`). A `data` with no
      digest is refused. `Harness.Drive.submit/2` stages it from the directory it is given and
      refuses it unless its digest is this one.
    * `setup`: a command run once in the checkout after the data is staged and before the run
      starts, outside the agent's tools, as two fields, `command` and `timeout` (whole seconds,
      1 to 86400). The run is not started when it fails, runs out of time, or changes a file git
      does not ignore.
    * `envelope`: the task's own limits over `envelope/0`, any of `max_prompt_tokens`,
      `max_output_tokens`, `max_tool_calls` and `deadline` (seconds), each a positive integer.
    * `env`: variable names (one `- NAME` line each) the task's checks and setup really need
      from the harness's environment — a test database password, say. Children run with one
      clean environment (`Harness.Execution.ChildEnv`): in every profile no `HARNESS_*`
      variable and no credential-shaped name reaches a child unless the task declares it
      here, and under the strict profile only the clean list plus these names. The names
      ride on the `AC-check` observation, so they are part of the approved criterion lock.
      The harness's own variables (`HARNESS_*`) cannot be declared: a refusal names the
      variable, never its value. A read-only task has no env.
    * `check_already_passes`: an override for a task whose visible check already passes on the
      starting tree (`documentation`, `refactoring` or `regression` only), written on one line
      with a reason: `check_already_passes: refactoring: <why>`. A `regression` check is the
      repository's existing gate, which passes before the change by design: the change is a
      work item judged by a person accepting its diff. The starting-tree check is not run when
      the task declares this. It is part of the approved criterion (the criterion lock) and is
      shown in status, the verdict and the acceptance text. An empty reason or another kind is
      refused.
    * `base`: the commit-ish the checkout is cut from (a chained task names the branch of the
      task before it), instead of `HEAD`. A submit that names another base is refused.
    * `sandbox`: a named check on the sandbox runner (`Harness.Mission.Sandbox`), as two fields:
      `check` (the runner's check name, e.g. `test`) and `deadline_s` (whole seconds, 1 to 3600;
      default 900). The done-condition runs it over the candidate commit built from the
      worktree; the criterion `AC-sandbox` reads it (exit 0 = met; a failed or missing record
      never passes). A read-only task has no sandbox check. The runner owns each check's
      longest deadline (900 s for its `test` check): the transport refuses a `deadline_s` over
      the check's maximum before uploading when the runner answers its `checks` command, so
      keep `deadline_s` within the runner check's limit.

  Fields are one level deep: `key:` on its own line, then indented `field: value` lines (or
  `- item` lines for a list).

  A task that is not read-only and has no `test` or no `scope` is refused: "done" would then be the
  agent's own word. `to_item/1` turns a task into the mission item the done-condition judges:
  an `AC-check` criterion over the test command (a probe on the check `task-test`, whose command
  is part of the criterion and so of the approved lock) and an `AC-scope` footprint, or, for a
  question, `AC-read-only`. A task with data adds `AC-data`: a probe on the check `task-data`
  whose command recomputes the data's digest, so data the run changed fails the task. A task with
  `sandbox` adds `AC-sandbox`: a probe on the check `task-sandbox`, whose observation carries the
  runner check name and its deadline (so they are part of the approved lock); the done-condition
  derives the sandbox check spec from that observation (`Catalogue.checks_from_criteria/1`). A task with
  `exunit` adds `AC-exunit` instead of a shell `test:` command: a committed ExUnit test
  (`suite` and one of `test` or `ac`), observed with the `exunit` observation
  (`AshAcceptance.AgentRun.Observe`); the done-condition derives an `exunit` check spec from
  it (`Catalogue.checks_from_criteria/1`) and runs it on the base commit's `test/` tree with
  the candidate's code (`Harness.Mission.ExUnitCheck`).
  """

  alias Harness.Drive.{Data, Diff}
  alias Harness.Mission.Catalogue

  @type t :: %{
          title: String.t() | nil,
          goal: String.t(),
          test: String.t() | nil,
          scope: [String.t()],
          read_only: boolean(),
          model: String.t() | nil,
          kind: :code | :ontology,
          data: %{path: String.t(), digest: String.t()} | nil,
          setup: %{command: String.t(), timeout: pos_integer()} | nil,
          sandbox: %{check: String.t(), deadline_s: pos_integer()} | nil,
          exunit: map() | nil,
          env: [String.t()],
          envelope: keyword(pos_integer()),
          check_already_passes: %{kind: String.t(), reason: String.t()} | nil,
          base: String.t() | nil
        }

  @keys ~w(title test scope read_only model kind data setup envelope check_already_passes base sandbox env exunit)
  # The prompt cap counts provider-reported input tokens, cached ones included
  # (`AshAgent.Run.Budget` settles what the provider reports). A long round that the window
  # guard keeps at a steady ~100–140k context re-reads that context every call from the
  # provider's cache, so the cached sum reaches the cap after only 30–50 calls — the bench
  # lane's stage-1 calibration parked all three foreign-task rounds there (96% cached).
  # 2M: the vendor no longer charges a budget for cached reads (#115), so the
  # envelope counts what the provider actually read. For the cached-heavy corpus
  # this covers the same ~100 heavy calls 10M did; an uncached run has a fifth
  # of the room (the number is agreed for the corpus, not a universal rule).
  # 1M uncached budget costs. A task narrows or widens its own envelope over this.
  @envelope [max_prompt_tokens: 2_000_000, max_tool_calls: 120, deadline: 2_700]
  # The limits a mission takes (`AshAgent.Mission`), in the order an item carries them.
  @envelope_keys ~w(max_prompt_tokens max_output_tokens max_tool_calls deadline)
  @envelope_atoms %{
    "max_prompt_tokens" => :max_prompt_tokens,
    "max_output_tokens" => :max_output_tokens,
    "max_tool_calls" => :max_tool_calls,
    "deadline" => :deadline
  }
  @data_keys ~w(path digest)
  @setup_keys ~w(command timeout)
  @sandbox_keys ~w(check deadline_s)
  @exunit_keys ~w(suite test ac)
  @max_sandbox_deadline_s 3_600
  @default_sandbox_deadline_s 900
  @env_name ~r/\A[A-Za-z_][A-Za-z0-9_]*\z/
  @max_setup_s 86_400
  @digest ~r/\Asha256:[0-9a-f]{64}\z/
  # A data path is quoted into a shell command and named in git: plain characters only.
  @data_path ~r/\A[A-Za-z0-9._\/-]+\z/

  @doc "The envelope an ad-hoc task runs under unless `submit/2` overrides it."
  @spec envelope() :: keyword()
  def envelope, do: @envelope

  @doc """
  Parse a task file. `{:error, reasons}` lists every problem, so a submitter fixes them in one pass.
  """
  @spec parse(String.t()) :: {:ok, t()} | {:error, [String.t()]}
  def parse(content) when is_binary(content) do
    with {:ok, front, body} <- split(content),
         {:ok, fields} <- fields(front) do
      {data, data_problems} = data(fields)
      {setup, setup_problems} = setup(fields)
      {sandbox, sandbox_problems} = sandbox(fields)
      {exunit, exunit_problems} = exunit(fields)
      {override, override_problems} = check_already_passes(fields)
      {envelope, envelope_problems} = envelope_overrides(fields)

      task = %{
        title: scalar(fields["title"]),
        goal: String.trim(body),
        test: scalar(fields["test"]),
        scope: if(is_map(fields["scope"]), do: [], else: List.wrap(fields["scope"])),
        read_only: fields["read_only"] in ["true", true],
        model: scalar(fields["model"]),
        kind: kind(fields["kind"]),
        data: data,
        setup: setup,
        sandbox: sandbox,
        exunit: exunit,
        env: if(is_map(fields["env"]), do: [], else: List.wrap(fields["env"])),
        envelope: envelope,
        check_already_passes: override,
        base: scalar(fields["base"])
      }

      case problems(task, fields) ++
             data_problems ++
             setup_problems ++
             sandbox_problems ++ exunit_problems ++ override_problems ++ envelope_problems do
        [] -> {:ok, task}
        problems -> {:error, problems}
      end
    end
  end

  defp problems(task, fields) do
    unknown = for k <- Map.keys(fields), k not in @keys, do: "unknown key #{inspect(k)}"

    base =
      [
        task.goal == "" && "the goal (the text after the front matter) is empty",
        fields["read_only"] not in [nil, "true", "false"] && "read_only must be true or false",
        is_map(fields["scope"]) && "scope is a list of path globs, one `- glob` line each",
        fields["kind"] not in [nil, "code", "ontology"] && "kind must be code or ontology",
        (task.kind == :ontology and task.read_only) &&
          "an ontology task changes files: it cannot be read-only",
        (task.kind == :ontology and is_nil(fields["data"])) &&
          "an ontology task needs data: its path and its digest (sha256:<64 hex digits>)",
        (fields["base"] != nil and not ref?(fields["base"])) &&
          "base must be a branch, tag or commit git accepts (not an option, a range or a reflog entry)",
        task.data && covered?(task.data.path, task.scope) &&
          "the data path #{task.data.path} is read-only: no scope glob may cover it",
        is_map(fields["env"]) && "env is a list of variable names, one `- NAME` line each",
        Enum.any?(task.env, &(not env_name?(&1))) &&
          "env names must be environment variable names (letters, digits, _): " <>
            Enum.map_join(Enum.reject(task.env, &env_name?/1), ", ", &inspect/1),
        task.check_already_passes && task.read_only &&
          "a read-only task has no visible check; remove check_already_passes"
      ]

    needs =
      if task.read_only do
        [
          task.test && "a read-only task has no test command",
          task.scope != [] && "a read-only task has no scope",
          task.sandbox && "a read-only task has no sandbox check",
          task.exunit && "a read-only task has no exunit check",
          task.env != [] && "a read-only task has no env"
        ]
      else
        [
          (blank?(task.test) and is_nil(task.exunit)) &&
            "a task that changes files needs a test command or an exunit check (or read_only: true)",
          (not blank?(task.test) and not is_nil(task.exunit)) &&
            "a task gives a test command or an exunit check, not both",
          task.scope == [] && "a task that changes files needs a scope: the paths it may change",
          Enum.any?(task.scope, &unsafe_path?/1) &&
            "a scope path must be relative and stay inside the repository"
        ]
      end

    unknown ++ Enum.filter(base ++ needs, &is_binary/1)
  end

  defp blank?(value), do: value in [nil, ""]

  defp env_name?(name) when is_binary(name), do: Regex.match?(@env_name, name)
  defp env_name?(_name), do: false

  # A field written as a map or a list where a value belongs is no value.
  defp scalar(value) when is_binary(value), do: value
  defp scalar(_value), do: nil

  defp kind("ontology"), do: :ontology
  defp kind(_code_or_refused), do: :code

  # `data:` is two fields; anything else, a bare path included, is refused and names the digest.
  defp data(%{"data" => %{} = fields}) do
    unknown = for k <- Map.keys(fields), k not in @data_keys, do: "unknown data key #{inspect(k)}"
    path = scalar(fields["path"])
    digest = scalar(fields["digest"])

    problems =
      unknown ++
        Enum.filter(
          [
            blank?(digest) &&
              "data needs a digest: sha256: followed by 64 lowercase hex digits",
            (not blank?(digest) and not Regex.match?(@digest, digest)) &&
              "the data digest must be sha256: followed by 64 lowercase hex digits, not #{inspect(digest)}",
            blank?(path) && "data needs a path: where it is staged in the checkout",
            (not blank?(path) and unsafe_data_path?(path)) &&
              "the data path must be relative, stay inside the repository and use only letters, digits, . _ - and /"
          ],
          &is_binary/1
        )

    if problems == [], do: {%{path: path, digest: digest}, []}, else: {nil, problems}
  end

  defp data(%{"data" => _other}),
    do:
      {nil,
       [
         "data needs a path and a digest, as fields: path: <dir> and digest: sha256:<64 hex digits>"
       ]}

  defp data(_fields), do: {nil, []}

  defp setup(%{"setup" => nil}),
    do: {nil, ["setup needs a command and a timeout, as fields: command: and timeout:"]}

  defp setup(%{"setup" => %{} = fields}) do
    unknown =
      for k <- Map.keys(fields), k not in @setup_keys, do: "unknown setup key #{inspect(k)}"

    command = scalar(fields["command"])
    timeout = positive(fields["timeout"])

    problems =
      unknown ++
        Enum.filter(
          [
            blank?(command) && "setup needs a command",
            (is_nil(timeout) or timeout > @max_setup_s) &&
              "setup needs a timeout: whole seconds from 1 to #{@max_setup_s}"
          ],
          &is_binary/1
        )

    if problems == [], do: {%{command: command, timeout: timeout}, []}, else: {nil, problems}
  end

  defp setup(%{"setup" => _other}),
    do: {nil, ["setup needs a command and a timeout, as fields: command: and timeout:"]}

  defp setup(_fields), do: {nil, []}

  # `sandbox:` is the runner check name and its deadline; anything else is refused.
  defp sandbox(%{"sandbox" => %{} = fields}) do
    unknown =
      for k <- Map.keys(fields), k not in @sandbox_keys, do: "unknown sandbox key #{inspect(k)}"

    check = scalar(fields["check"])

    deadline =
      case fields["deadline_s"] do
        nil -> @default_sandbox_deadline_s
        value -> positive(value)
      end

    problems =
      unknown ++
        Enum.filter(
          [
            blank?(check) && "sandbox needs a check: the runner's check name (e.g. test)",
            (not blank?(check) and String.match?(check, ~r/\s/)) &&
              "the sandbox check name must be one word, not #{inspect(check)}",
            (is_nil(deadline) or deadline > @max_sandbox_deadline_s) &&
              "sandbox deadline_s must be whole seconds from 1 to #{@max_sandbox_deadline_s}"
          ],
          &is_binary/1
        )

    if problems == [],
      do: {%{check: check, deadline_s: deadline}, []},
      else: {nil, problems}
  end

  defp sandbox(%{"sandbox" => _other}),
    do:
      {nil,
       [
         "sandbox needs a check: the runner's check name, as fields: check: <name> and " <>
           "deadline_s: <seconds>"
       ]}

  defp sandbox(_fields), do: {nil, []}

  # `exunit:` is the suite and one committed test reference (`test:`) or `ac` tag.
  defp exunit(%{"exunit" => %{} = fields}) do
    unknown =
      for k <- Map.keys(fields), k not in @exunit_keys, do: "unknown exunit key #{inspect(k)}"

    suite = scalar(fields["suite"])
    test_ref = scalar(fields["test"])
    ac = scalar(fields["ac"])

    problems =
      unknown ++
        Enum.filter(
          [
            blank?(suite) && "exunit needs a suite: its suite name",
            (fields["test"] in [nil] and fields["ac"] in [nil]) &&
              "exunit needs a test (file::test name) or an ac tag",
            (fields["test"] != nil and fields["ac"] != nil) &&
              "exunit names a test (file::test name) or an ac tag, not both",
            is_map(fields["test"]) && "exunit test must be one value: file::test name",
            is_map(fields["ac"]) && "exunit ac must be one value: the test's ac tag",
            (not blank?(test_ref) and not exunit_test_ref?(test_ref)) &&
              "exunit's test must be file::test name with the file under test/",
            (not blank?(ac) and String.match?(ac, ~r/\s/)) &&
              "exunit's ac tag must not contain whitespace"
          ],
          &is_binary/1
        )

    if problems == [] do
      exunit = %{suite: suite}

      exunit =
        if is_binary(test_ref),
          do: Map.put(exunit, :test, test_ref),
          else: Map.put(exunit, :ac, ac)

      {exunit, []}
    else
      {nil, problems}
    end
  end

  defp exunit(%{"exunit" => _other}),
    do:
      {nil,
       [
         "exunit needs a suite and one of test: (file::test name) or ac:, as fields"
       ]}

  defp exunit(_fields), do: {nil, []}

  defp exunit_test_ref?(ref) do
    case String.split(ref, "::", parts: 2) do
      ["test/" <> rest = file, name] when rest != "" and name != "" ->
        not String.starts_with?(rest, "/") and
          Enum.all?(Path.split(file), fn segment -> segment not in ["..", "."] end)

      _other ->
        false
    end
  end

  # `check_already_passes: refactoring: <why>` is one line: kind and a written reason;
  # only documentation, refactoring and regression may already pass their check.
  defp check_already_passes(%{"check_already_passes" => nil}), do: {nil, []}

  defp check_already_passes(%{"check_already_passes" => value}) when is_binary(value) do
    case String.split(value, ":", parts: 2) do
      [kind, reason] ->
        kind = String.trim(kind)
        reason = String.trim(reason)

        cond do
          kind not in ["documentation", "refactoring", "regression"] ->
            {nil,
             [
               "check_already_passes is only allowed for documentation, refactoring or regression, not #{inspect(kind)}"
             ]}

          reason == "" ->
            {nil,
             [
               "check_already_passes needs a written reason: check_already_passes: #{kind}: <why>"
             ]}

          true ->
            {%{kind: kind, reason: reason}, []}
        end

      _other ->
        {nil,
         [
           "check_already_passes needs a kind and a reason: check_already_passes: refactoring: <why>"
         ]}
    end
  end

  defp check_already_passes(%{"check_already_passes" => _other}) do
    {nil,
     [
       "check_already_passes needs a kind and a reason on one line: check_already_passes: refactoring: <why>"
     ]}
  end

  defp check_already_passes(_fields), do: {nil, []}

  defp envelope_overrides(%{"envelope" => %{} = fields}) when map_size(fields) > 0 do
    unknown =
      for k <- Map.keys(fields),
          k not in @envelope_keys,
          do: "unknown envelope key #{inspect(k)} (#{Enum.join(@envelope_keys, ", ")})"

    {limits, bad} =
      for key <- @envelope_keys, Map.has_key?(fields, key), reduce: {[], []} do
        {limits, bad} ->
          case positive(fields[key]) do
            nil -> {limits, ["envelope #{key} must be a positive whole number" | bad]}
            n -> {[{Map.fetch!(@envelope_atoms, key), n} | limits], bad}
          end
      end

    case unknown ++ Enum.reverse(bad) do
      [] -> {Enum.reverse(limits), []}
      problems -> {[], problems}
    end
  end

  defp envelope_overrides(%{"envelope" => _empty_or_value}),
    do: {[], ["envelope names no limit: give one or more of #{Enum.join(@envelope_keys, ", ")}"]}

  defp envelope_overrides(_fields), do: {[], []}

  defp positive(value) when is_binary(value) do
    case Integer.parse(value) do
      {n, ""} when n > 0 -> n
      _ -> nil
    end
  end

  defp positive(_value), do: nil

  defp unsafe_data_path?(path),
    do: unsafe_path?(path) or not Regex.match?(@data_path, path) or "." in Path.split(path)

  # Whether a scope glob covers the data path, a file under it, or starts inside it.
  # `Harness.Drive.submit/2` checks every staged file as well.
  defp covered?(path, scope) do
    Diff.outside_scope([%{"path" => path}, %{"path" => path <> "/x"}], scope) != [
      path,
      path <> "/x"
    ] or
      Enum.any?(
        scope,
        &(String.starts_with?(literal_prefix(&1), path <> "/") or literal_prefix(&1) == path)
      )
  end

  defp literal_prefix(glob), do: glob |> String.split("*", parts: 2) |> hd()

  # A ref git takes as a revision and cannot read as an option, a range, a reflog entry or a
  # path: plain name characters, no `..`, no leading `-` or `/`, no trailing `/`, `.` or `.lock`.
  defp ref?(value) when is_binary(value) do
    Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9._\/-]*\z/, value) and
      not String.contains?(value, ["..", "//", "/."]) and
      not String.ends_with?(value, ["/", ".", ".lock"])
  end

  defp ref?(_value), do: false

  defp unsafe_path?(path),
    do: String.starts_with?(path, "/") or ".." in Path.split(path) or path == ""

  defp split(content) do
    case String.split(content, ~r/^---\s*$/m, parts: 3) do
      ["", front, body] -> {:ok, front, body}
      _ -> {:error, ["a task starts with a front matter between two `---` lines, then the goal"]}
    end
  end

  # `key: value` lines; `key:` followed by indented `- item` lines for a list, or by indented
  # `field: value` lines for one level of fields. A key with both is refused.
  defp fields(front) do
    front
    |> String.split("\n")
    |> Enum.reject(&(String.trim(&1) == "" or String.starts_with?(String.trim(&1), "#")))
    |> Enum.reduce_while({:ok, %{}, nil}, fn line, {:ok, acc, last} ->
      trimmed = String.trim(line)
      indented? = String.match?(line, ~r/\A\s/)
      open = last && Map.get(acc, last)

      cond do
        String.starts_with?(trimmed, "- ") and last != nil and not is_map(open) ->
          item = unquote_value(String.slice(trimmed, 2..-1//1))
          {:cont, {:ok, Map.update!(acc, last, &(List.wrap(&1 || []) ++ [item])), last}}

        String.starts_with?(trimmed, "- ") and is_map(open) ->
          {:halt, {:error, ["#{last} mixes fields and list items"]}}

        indented? and last != nil and (is_nil(open) or is_map(open)) and pair?(trimmed) ->
          {field, value} = pair(trimmed)
          {:cont, {:ok, Map.put(acc, last, Map.put(open || %{}, field, value)), last}}

        indented? and is_list(open) and pair?(trimmed) ->
          {:halt, {:error, ["#{last} mixes list items and fields"]}}

        pair?(trimmed) ->
          {key, value} = pair(trimmed)
          {:cont, {:ok, Map.put(acc, key, value), key}}

        true ->
          {:cont, {:ok, acc, last}}
      end
    end)
    |> case do
      {:ok, fields, _last} -> {:ok, fields}
      {:error, _} = error -> error
    end
  end

  defp pair?(trimmed), do: match?([_, _], String.split(trimmed, ":", parts: 2))

  defp pair(trimmed) do
    [key, value] = String.split(trimmed, ":", parts: 2)
    value = String.trim(value)
    {String.trim(key), if(value == "", do: nil, else: unquote_value(value))}
  end

  # A value wrapped in a matched pair of quotes loses the pair — one layer.
  # A value that merely contains quotes (a gate command, say) is kept as
  # written: trimming quote characters from the ends would eat the closing
  # quote of an embedded `"..."` and break the command.
  defp unquote_value(value) do
    value = String.trim(value)
    unpair(value, "\"") || unpair(value, "'") || value
  end

  defp unpair(value, quote) do
    if String.length(value) >= 2 and String.starts_with?(value, quote) and
         String.ends_with?(value, quote),
       do: String.slice(value, 1, String.length(value) - 2),
       else: nil
  end

  @doc """
  The mission item of `task`, keyed `adhoc/<key>`: the shape `Harness.Mission.Missions.define_and_approve_item/2`
  takes. `key` names the task (a unique string per submission).
  """
  @spec to_item(t(), String.t()) :: map()
  def to_item(task, key) do
    item_key = "adhoc/" <> key

    criteria =
      if task.read_only do
        [
          criterion(item_key, "AC-read-only", "No file changed: the task is a question.", [
            %{"type" => "footprint", "max_files" => 0}
          ])
        ]
      else
        observe = %{"type" => "probe", "check" => "task-test", "command" => task.test}

        observe =
          case Map.get(task, :env, []) do
            [] -> observe
            names -> Map.put(observe, "env", names)
          end

        [
          task.test &&
            criterion(item_key, "AC-check", "The task's test command exits 0 on the result.", [
              observe
            ])
            |> put_override(task),
          task.exunit && exunit_criterion(item_key, task) |> put_override(task),
          criterion(item_key, "AC-scope", "Only the task's scope changed.", [
            %{"type" => "footprint", "within" => task.scope}
          ])
        ]
        |> Enum.reject(&(&1 in [nil, false]))
      end

    criteria =
      criteria ++
        data_criterion(item_key, Map.get(task, :data)) ++
        sandbox_criterion(item_key, Map.get(task, :sandbox))

    envelope = Keyword.merge(@envelope, Map.get(task, :envelope) || [])

    Map.merge(
      %{
        goal_item: item_key,
        goal_version: 1,
        goal: task.goal,
        prompt: task.goal,
        criteria: criteria,
        criteria_lock: Catalogue.criteria_lock(criteria),
        write_scope: %{"paths" => if(task.read_only, do: [], else: task.scope)}
      },
      Map.new(envelope)
    )
  end

  defp data_criterion(_key, nil), do: []

  defp data_criterion(key, %{path: path, digest: digest}) do
    [
      criterion(key, "AC-data", "The task's data is unchanged: its digest is #{digest}.", [
        %{
          "type" => "probe",
          "check" => "task-data",
          "command" => Data.check_command(path, digest)
        }
      ])
    ]
  end

  @doc "The `exunit` check spec a task's `exunit:` field declares, or nil (`Harness.Mission.ExUnitCheck`)."
  @spec exunit_spec(t()) :: map() | nil
  def exunit_spec(%{exunit: %{} = exunit} = task) do
    base = %{"id" => "task-exunit", "kind" => "exunit", "suite" => exunit.suite}

    spec =
      case exunit do
        %{test: test} when is_binary(test) ->
          [file, _name] = String.split(test, "::", parts: 2)
          Map.merge(base, %{"test" => test, "file" => file})

        %{ac: ac} when is_binary(ac) ->
          Map.put(base, "ac", ac)

        _ ->
          nil
      end

    case {spec, Map.get(task, :env, [])} do
      {%{} = spec, names} when names != [] -> Map.put(spec, "env", names)
      {spec, _names} -> spec
    end
  end

  def exunit_spec(_task), do: nil

  @doc "The `exunit` observation a task's `exunit:` field declares, or nil."
  @spec exunit_observation(t()) :: map() | nil
  def exunit_observation(%{exunit: %{} = exunit} = task) do
    observation =
      case exunit do
        %{test: test} when is_binary(test) ->
          %{"type" => "exunit", "suite" => exunit.suite, "test" => test, "check" => "task-exunit"}

        %{ac: ac} when is_binary(ac) ->
          %{"type" => "exunit", "suite" => exunit.suite, "ac" => ac, "check" => "task-exunit"}

        _ ->
          nil
      end

    case {observation, Map.get(task, :env, [])} do
      {%{} = observation, names} when names != [] -> Map.put(observation, "env", names)
      {observation, _names} -> observation
    end
  end

  def exunit_observation(_task), do: nil

  defp exunit_criterion(key, task) do
    exunit = task.exunit

    descriptor =
      case exunit do
        %{test: test} -> "test #{test}"
        %{ac: ac} -> "tagged ac #{ac}"
      end

    criterion(key, "AC-exunit", "The committed ExUnit #{descriptor} passes.", [
      exunit_observation(task)
    ])
  end

  defp sandbox_criterion(_key, nil), do: []

  defp sandbox_criterion(key, %{check: check, deadline_s: deadline_s}) do
    [
      criterion(
        key,
        "AC-sandbox",
        "The change passes the sandbox runner's check #{check} (#{deadline_s} s at most).",
        [
          %{
            "type" => "probe",
            "check" => "task-sandbox",
            "sandbox" => %{"check" => check, "deadline_s" => deadline_s}
          }
        ]
      )
    ]
  end

  defp put_override(nil, _task), do: nil

  defp put_override(criterion, task) do
    case Map.get(task, :check_already_passes) do
      %{kind: kind, reason: reason} ->
        Map.put(criterion, "check_already_passes", %{"kind" => kind, "reason" => reason})

      _ ->
        criterion
    end
  end

  defp criterion(key, ac, wording, observe),
    do: %{
      "id" => "#{key}/#{ac}",
      "version" => 1,
      "item" => key,
      "wording" => wording,
      "observe" => observe
    }
end
