defmodule Harness.Memory.Checkpoint do
  @moduledoc """
  Writes a `checkpoint` `Harness.Memory.Record`: the run's trustworthy
  restart point, carrying the seven fields of the design contract
  (2026-11-15): goal, acceptance, changes, tests run, failed hypotheses,
  open uncertainties, next action.

  The fields are extracted **deterministically** from the run journal and
  the mission contract (goal/acceptance) where one is linked. Only when
  the deterministic extraction leaves a gap does a chat-assist fill it —
  a best-effort call that, if it fails, still writes the checkpoint with
  whatever the journal determined. The record is written through
  `Harness.Memory.Embedder` (claim embedding + identity guard) so it is
  searchable like any other record. Scope is the run's workspace when a
  mission with a workspace is linked, else project.

  ## Where to call it — missing hook point

  The run lifecycle has **no compaction boundary**: a run's journal
  (the `AshAgent.Run.Journal` message store) is retained whole, and the
  host's `Harness.AgentRuntime` implements only `loop_options/3` (there is
  nothing to compact). The vendor `AshAgent.Runtime` behaviour offers an
  optional per-step `around_step/2` callback, but that is step telemetry,
  not a compaction boundary — and a checkpoint belongs at *run* completion,
  which `Harness.Memory.CompletionHook` (wired through `around_step/2`)
  already observes.

  Until a compaction boundary exists in the run lifecycle, `checkpoint/2`
  is exposed for the caller to invoke at that boundary (and is a safe
  one-liner in any acceptance harness); this module deliberately does not
  invent one.
  """

  require Logger
  require Ash.Query

  alias Harness.Execution.{Identity, Run, Step}
  alias Harness.Memory.Embedder
  alias Harness.Memory.Extractor
  alias Harness.Memory.Extractor.ChatAssist
  alias Harness.Mission.Mission
  alias Harness.Mission.Workspace

  @doc """
  Write the checkpoint record for `run_id`.

  Options:

    * `:actor` — the writing principal (default: the owner).

  Returns `{:ok, Harness.Memory.Record}` or `{:error, reason}`. Never
  raises; the run is unaffected either way.
  """
  def checkpoint(run_id, opts \\ []) when is_binary(run_id) do
    actor = Keyword.get(opts, :actor) || Identity.owner_actor()

    case load_run(run_id) do
      {:ok, run} ->
        case load_steps(run) do
          {:ok, steps} ->
            mission = mission_of(run)
            workspace = if mission, do: workspace_of(mission), else: nil

            fields = deterministic_fields(run, steps, mission)
            fields = assist_if_needed(fields, run, steps)

            attrs = %{
              scope: if(workspace, do: "workspace", else: "project"),
              record_type: "checkpoint",
              claim: claim(run, fields),
              source_run_id: run.id,
              source_step_id: nil,
              cited_digest: nil
            }

            case Embedder.write(attrs, actor) do
              {:ok, record} -> {:ok, record}
              {:error, reason} -> {:error, reason}
            end

          {:error, reason} ->
            {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  catch
    # Erlang raw errors (e.g. {:badmap, _}) are not exception structs;
    # inspect both shapes instead of assuming one.
    :error, exception ->
      message =
        case exception do
          %_module{__exception__: _} -> Exception.message(exception)
          other -> inspect(other)
        end

      Logger.warning("memory: checkpoint for run #{run_id} raised #{message}")
      {:error, {:raised, message}}
  end

  # -- run / mission loading ----------------------------------------------

  defp load_run(run_id) do
    case Ash.read_one(
           Run
           |> Ash.Query.new()
           |> Ash.Query.filter(id == ^run_id),
           authorize?: false
         ) do
      # read_one for a missing row is {:ok, nil} — the run does not exist.
      {:ok, run} when not is_nil(run) -> {:ok, run}
      _ -> {:error, {:no_run, run_id}}
    end
  end

  defp load_steps(run) do
    case Ash.read(
           Step
           |> Ash.Query.new()
           |> Ash.Query.filter(run_id == ^run.id)
           |> Ash.Query.sort(seq: :asc),
           authorize?: false
         ) do
      {:ok, steps} -> {:ok, steps}
      {:error, reason} -> {:error, {:steps, reason}}
    end
  end

  # The run's subject, when it is a mission (runs without a subject get a
  # project-scoped checkpoint).
  defp mission_of(run) do
    case {run.subject_type, run.subject_id} do
      {type, id} when is_binary(type) and is_binary(id) and id != "" ->
        if String.contains?(type, "Mission") do
          # No `limit:` — Ash.read_one/2 has no such option (read-one
          # semantics are built in); passing one raises a
          # Spark.Options.ValidationError, which the rescue below would
          # swallow into a nil mission and silently lose the workspace scope.
          case Ash.read_one(
                 Mission
                 |> Ash.Query.new()
                 |> Ash.Query.filter(key == ^id),
                 authorize?: false
               ) do
            {:ok, mission} -> mission
            _ -> nil
          end
        else
          nil
        end

      _ ->
        nil
    end
  rescue
    e ->
      # Log the swallow: an invalid option (e.g. a `limit:` on read_one)
      # used to fail here and silently degrade to a project-scoped
      # checkpoint with no trace.
      Logger.debug("memory: mission resolution failed: #{Exception.message(e)}")
      nil
  end

  defp workspace_of(mission) do
    # No `limit:` — see mission_of/1: read_one has no such option.
    case Ash.read_one(
           Workspace
           |> Ash.Query.new()
           |> Ash.Query.filter(mission_id == ^mission.id),
           authorize?: false
         ) do
      {:ok, workspace} -> workspace
      _ -> nil
    end
  rescue
    e ->
      Logger.debug("memory: workspace resolution failed: #{Exception.message(e)}")
      nil
  end

  # -- the seven fields -----------------------------------------------------

  defp deterministic_fields(run, steps, mission) do
    digest = Extractor.steps_digest(steps)

    %{
      goal: run.input || spec_value(mission, "goal"),
      acceptance: spec_value(mission, "acceptance") || plan_value(mission, "acceptance"),
      changes: changes_of(digest),
      tests_run: tests_of(digest),
      failed_hypotheses: failed_of(digest, run),
      open_uncertainties: open_of(digest, run),
      next_action: next_action_of(run)
    }
  end

  defp spec_value(nil, _key), do: nil

  defp spec_value(mission, key) do
    value =
      mission.spec
      |> case do
        map when is_map(map) -> map[key] || map[String.to_atom(key)]
        _ -> nil
      end

    textify(value)
  end

  defp plan_value(nil, _key), do: nil

  defp plan_value(mission, key) do
    mission.plan
    |> case do
      map when is_map(map) -> map[key]
      _ -> nil
    end
    |> textify()
  end

  @edit_tools MapSet.new(
                ~w(ash_edit edit write write_file apply_patch patch create_file str_replace_editors)
              )
  @test_tools MapSet.new(~w(run_tests mix_test mix_test_async test))

  defp changes_of(digest) do
    Enum.flat_map(digest, fn step ->
      for tool <- step.tools,
          MapSet.member?(@edit_tools, tool.name) or tool.name == nil,
          path <- tool.files,
          path not in ~w(README.md LICENSE) do
        path
      end
    end)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp tests_of(digest) do
    digest
    |> Enum.flat_map(& &1.tools)
    |> Enum.filter(fn tool ->
      is_test = MapSet.member?(@test_tools, tool.name)
      is_test or (is_binary(tool.command) and Regex.match?(~r/^\s*mix test\b/i, tool.command))
    end)
    |> Enum.map(fn tool -> "#{command_or_name(tool)} (exit #{exit_text(tool.exit_code)})" end)
  end

  defp failed_of(digest, run) do
    Enum.flat_map(digest, fn step ->
      for tool <- step.tools,
          code = tool.exit_code,
          is_integer(code) and code > 0 do
        "#{command_or_name(tool)} (exit #{code})"
      end
    end) ++
      run_error(run)
  end

  # The run state machine stores `status` as an atom (`:completed`,
  # `:failed`, ...); the field renderings below speak strings.
  defp status_of(%{status: status}) when is_atom(status), do: Atom.to_string(status)
  defp status_of(%{status: status}) when is_binary(status), do: status
  defp status_of(_), do: nil

  # `failure_class` and `blocked_on` are atom states; render them as text.
  defp text_of(nil), do: nil
  defp text_of(atom) when is_atom(atom), do: Atom.to_string(atom)
  defp text_of(binary) when is_binary(binary), do: binary

  defp run_error(run) do
    if status_of(run) == "failed" do
      ["run failed: " <> (run.error_code || text_of(run.failure_class) || "unclassified")]
    else
      []
    end
  end

  defp open_of(digest, run) do
    list =
      Enum.flat_map(digest, fn step ->
        for tool <- step.tools,
            is_nil(tool.exit_code),
            Regex.match?(~r/\b(error|fail(?:ed|ure)?|exception|panic)\b/i, tool.snippet) do
          "unverified: " <> command_or_name(tool) <> " (no exit code recorded)"
        end
      end)

    case status_of(run) do
      "failed" ->
        ["run failed: " <> (run.error_code || text_of(run.failure_class) || "unclassified")] ++
          list

      status when status in ~w(blocked waiting) ->
        ["run blocked: " <> (text_of(run.blocked_on) || "unrecorded dependency")] ++ list

      "cancelled" ->
        list

      "running" ->
        ["run still running"] ++ list

      _ ->
        list
    end
  end

  defp next_action_of(run) do
    case status_of(run) do
      "completed" ->
        "none (run completed)"

      "failed" ->
        "investigate: " <> (run.error_code || run.failure_class || "run failure")

      "cancelled" ->
        "none (run cancelled)"

      status when status in ~w(blocked waiting) ->
        "resume: " <> (text_of(run.blocked_on) || "blocked dependency")

      status when status in ~w(running queued) ->
        "resume run #{run.run_key}"

      status ->
        "unknown (run status: #{inspect(status)})"
    end
  end

  defp command_or_name(tool) do
    tool.command || tool.name || "command"
  end

  defp exit_text(nil), do: "unknown"
  defp exit_text(code) when is_integer(code), do: "#{code}"

  defp textify(nil), do: nil
  defp textify(binary) when is_binary(binary), do: binary
  defp textify(list) when is_list(list), do: list |> Enum.map(&textify/1) |> Enum.join(", ")
  defp textify(term), do: inspect(term)

  # -- chat-assist (best-effort) ------------------------------------------

  defp assist_if_needed(fields, run, steps) do
    if needs_assist?(fields, steps) do
      journal = Enum.join(Extractor.journal_lines(run, steps), "\n")

      case ChatAssist.json(assist_system(), assist_user(journal, fields)) do
        {:ok, body} ->
          merge_assist(fields, body)

        {:error, reason} ->
          Logger.warning("memory: checkpoint assist failed: #{inspect(reason)}")
          fields
      end
    else
      fields
    end
  end

  defp needs_assist?(fields, steps) do
    is_nil(fields.goal) or
      is_nil(fields.acceptance) or
      (Enum.all?(
         [fields.changes, fields.tests_run, fields.failed_hypotheses, fields.open_uncertainties],
         &Enum.empty?/1
       ) and steps != [])
  end

  defp assist_system do
    """
    You complete a run checkpoint. The seven fields of the JSON object you
    return: goal, acceptance, changes, tests_run, failed_hypotheses,
    open_uncertainties, next_action.
    - goal / acceptance / next_action: one short string each.
    - changes / tests_run / failed_hypotheses / open_uncertainties: arrays of
      short strings (file paths for changes; "command (exit N)" for the rest).
    Use only what the journal supports; an empty array is a valid answer.
    Reply with JSON only.
    """
  end

  defp assist_user(journal, fields) do
    known =
      fields
      |> Enum.map(fn {key, value} ->
        rendered =
          case value do
            nil -> "unknown"
            list when is_list(list) and list == [] -> "none"
            list when is_list(list) -> Enum.join(Enum.map(list, &to_string/1), "; ")
            other -> to_string(other)
          end

        "- #{key}: #{rendered}"
      end)
      |> Enum.join("\n")

    """
    #{journal}

    Known fields (fill only the gaps):
    #{known}
    """
  end

  # The model only fills gaps; every deterministic value stands.
  defp merge_assist(fields, body) do
    fields
    |> Map.new()
    |> Enum.map(fn {key, current} ->
      replacement = gap?(current) && body_value(body, key)
      {key, replacement || current}
    end)
    |> Map.new()
  end

  defp gap?(nil), do: true
  defp gap?([]), do: true
  defp gap?(_), do: false

  defp body_value(body, key) do
    # The body is decoded JSON: string keys. The fields map speaks atoms.
    value = body[Atom.to_string(key)]

    case value do
      nil -> nil
      binary when is_binary(binary) -> binary
      list when is_list(list) -> Enum.map(list, &textify/1)
      term -> textify(term)
    end
  end

  # -- claim -----------------------------------------------------------------

  defp claim(run, fields) do
    """
    checkpoint(run #{run.id} key=#{run.run_key})
    goal: #{value(fields.goal)}
    acceptance: #{value(fields.acceptance)}
    changes: #{join(fields.changes)}
    tests_run: #{join(fields.tests_run)}
    failed_hypotheses: #{join(fields.failed_hypotheses)}
    open_uncertainties: #{join(fields.open_uncertainties)}
    next_action: #{value(fields.next_action)}
    """
  end

  defp value(nil), do: "unknown"
  defp value(text) when is_binary(text), do: String.trim(text)
  defp value(list) when is_list(list), do: list |> Enum.map(&textify/1) |> Enum.join("; ")
  defp value(term), do: inspect(term)

  defp join([]), do: "none"

  defp join(list) when is_list(list),
    do: Enum.map(list, &textify/1) |> Enum.take(10) |> Enum.join("; ")

  defp join(term), do: textify(term)
end
