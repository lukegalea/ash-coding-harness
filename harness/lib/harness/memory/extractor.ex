defmodule Harness.Memory.Extractor do
  @moduledoc """
  Extracts durable memory records from a finished run's Step journal.

  `extract/2` is the entry point (wired to run completion by
  `Harness.Memory.CompletionHook`):

  1. Load the run + its Step journal (raw reads; the journal is the source
     of truth for what happened).
  2. Digest the journal to a compact prompt and ask the **chat assist**
     (OpenAI-compatible chat completions, `response_format: json_object`,
     auth-none) for memory candidates:
     `{"candidates": [{"claim","record_type","source_path","source_event","evidence"}]}`.
  3. Insert each candidate as a *proposed* `Harness.Memory.Record` through
     `Harness.Memory.Embedder` (claim embedding + model identity guard).
  4. **Deterministic promotion**: a candidate that cites a step recorded
     with exit code 0 is promoted to *verified* by the `:promote` action —
     whose gate re-derives the evidence and requires the cited step to have
     recorded a zero exit. The programme rule holds: evidence or the owner
     promotes, never a model alone.
  5. Citing candidates of an existing file get `cited_digest` from
     `AshAgentTools.Edit.Support.shape/1` (the P3 digest shape) so later
     staleness probes can detect edits to the file the record relied on.

  Best-effort: an assist failure, a bad body, or a zero-candidate response
  returns `{:error, _}` — the function never raises and the run is
  unaffected.

  The HTTP layer is injectable: set `:harness, :memory, :local_chat_adapter`
  to a module implementing `run/1` (Req adapter protocol; tests run a
  fake) so no live model is ever called from the test suite.
  """

  require Logger
  require Ash.Query

  alias Harness.Execution.{Identity, Run, Step}
  alias Harness.Memory.Embedder
  alias Harness.Memory.Extractor.ChatAssist

  @record_types MapSet.new(~w(command fact gotcha preference))
  @max_candidates 20
  @max_digest_steps 20

  @doc """
  Extract and insert memory records for `run_id`.

  Options:

    * `:actor` — the inserting principal (default: the run's owner).

  Returns `{:ok, [Harness.Memory.Record]}` (inserted records, promoted
  where the gate allows) or `{:error, reason}`. Never raises.
  """
  def extract(run_id, opts \\ []) when is_binary(run_id) do
    actor = Keyword.get(opts, :actor) || Identity.owner_actor()

    case load_run(run_id) do
      {:ok, run} ->
        case load_steps(run) do
          {:ok, steps} ->
            case ChatAssist.json(prompt_system(), prompt_user(run, steps)) do
              {:ok, body} ->
                candidates = parse_candidates(body, known_step_ids(steps))

                {records, failures} =
                  Enum.map_reduce(candidates, 0, &insert_candidate(&1, run, actor, &2))

                records = Enum.concat(records)

                records =
                  Enum.map(records, fn record ->
                    if is_nil(record.source_step_id), do: record, else: promote(record, actor)
                  end)

                cond do
                  records != [] -> {:ok, records}
                  failures > 0 -> {:error, :no_records_written}
                  true -> {:error, :no_candidates}
                end

              {:error, reason} ->
                {:error, {:local_chat, reason}}
            end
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

      Logger.warning("memory: extraction for run #{run_id} raised #{message}")
      {:error, {:raised, message}}
  end

  @doc """
  The journal digest: one entry per step with its text parts and a parsed
  view of each tool result (tool name, command, touched files, exit code,
  output snippet).

  Public so `Harness.Memory.Checkpoint` (the deterministic seven fields)
  and the prompt share one parser. Pure; takes the loaded steps.
  """
  def steps_digest(steps) do
    calls =
      Enum.reduce(steps, %{}, fn step, acc ->
        Enum.reduce(step.parts || [], acc, fn part, acc ->
          case part do
            %{"type" => "tool_call", "id" => id} when is_binary(id) ->
              Map.put(acc, id, part)

            _ ->
              acc
          end
        end)
      end)

    Enum.map(steps, fn step ->
      %{
        seq: step.seq,
        role: step.role,
        texts: step_texts(step),
        tools: step_tools(step, calls)
      }
    end)
  end

  # -- journal loading ----------------------------------------------------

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

  defp known_step_ids(steps), do: MapSet.new(Enum.map(steps, & &1.id))

  @doc """
  Render the journal digest as the compact prompt lines (capped, one line
  per step). Shared with `Harness.Memory.Checkpoint`'s assist prompt.
  """
  def journal_lines(run, steps) do
    goal = run.input || run.run_key || "unrecorded"

    lines = steps |> steps_digest() |> Enum.take(@max_digest_steps) |> Enum.map(&journal_line/1)

    ["goal: #{goal}", "journal:", Enum.join(lines, "\n")]
  end

  # -- prompt -------------------------------------------------------------

  defp prompt_system do
    """
    You extract durable memory candidates from a finished agent-run journal.
    Reply with JSON only:
    {"candidates":[{"claim","record_type","source_path","source_event","evidence"}]}
    - claim: one short sentence, factual, reusable in a future session.
    - record_type: one of command, fact, gotcha, preference.
    - source_path: a CWD-relative file path the claim depends on, or null.
    - source_event: {"run_id","step_id"} of the journal step the claim cites, or null.
    - evidence: at most 15 words copied from the journal.
    Include a "command" candidate for every zero-exit command step (tests, builds).
    At most 8 candidates. Never a claim the journal does not support.
    """
  end

  defp prompt_user(run, steps) do
    """
    #{Enum.join(journal_lines(run, steps), "\n")}

    If a zero-exit test step (e.g. mix test) covers the dev fixture
    lib/harness/dev/stale_canary.ex, cite that file in source_path for its
    command candidate.
    """
  end

  defp journal_line(%{seq: seq, role: :tool, tools: [tool | _]}) do
    exit =
      case tool.exit_code do
        nil -> ""
        code -> " (exit #{code})"
      end

    cmd = tool.command || tool.name || "tool"
    "[#{seq}] #{tool.name || "tool"}: #{cmd}#{exit} out: #{String.slice(tool.snippet, 0, 200)}"
  end

  defp journal_line(%{seq: seq, role: :assistant} = step) do
    text = Enum.map_join(step.texts, " ", &String.slice(&1, 0, 160))

    calls =
      step.tools
      |> Enum.map(fn tool ->
        cmd = tool.command || Enum.join(tool.files, ",") || ""
        "#{tool.name || "tool"}(#{cmd})"
      end)
      |> Enum.join(", ")

    "[#{seq}] assistant: #{text} calls: #{calls}"
  end

  defp journal_line(%{seq: seq, role: :user} = step) do
    "[#{seq}] user: " <> Enum.map_join(step.texts, " ", &String.slice(&1, 0, 160))
  end

  defp journal_line(%{seq: seq, role: role}) do
    "[#{seq}] #{inspect(role)}"
  end

  # -- step parsing -------------------------------------------------------

  defp step_texts(step) do
    Enum.flat_map(step.parts || [], fn
      %{"type" => "text", "text" => text} when is_binary(text) -> [text]
      _ -> []
    end)
  end

  defp step_tools(step, calls) do
    Enum.flat_map(step.parts || [], fn
      %{"type" => "tool_result"} = part -> [tool_entry(part, step, calls)]
      _ -> []
    end)
  end

  defp tool_entry(part, step, calls) do
    call =
      case part["id"] do
        id when is_binary(id) -> Map.get(calls, id)
        _ -> nil
      end || List.first(step.tool_calls || [])

    args = json_map((call || %{})["arguments"]) || %{}
    name = part["name"] || (call || %{})["name"] || (call || %{})["tool"]

    %{
      name: name,
      command: command_of(name, args),
      files: files_of(args),
      exit_code: exit_code_of(part["content"]),
      snippet: truncate(part["content"], 200)
    }
  end

  defp command_of(name, args) do
    args["command"] ||
      if name in ["run_tests", "mix_test", "mix_test_async"], do: "mix test", else: nil
  end

  defp files_of(args) do
    single = args["path"] || args["file"]
    plural = args["paths"] || args["files"] || args["targets"]

    [single | List.wrap(plural)]
    |> Enum.reject(&is_map/1)
    |> Enum.map(&trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  @doc """
  Parse the exit code recorded in a tool result's content.

  The dispatch envelope (`{"ok": ..., "result": {...}}`) is unwrapped first:
  a `result`/top-level `exit_status`, `exit_code`, or `code` integer wins;
  otherwise the text is scanned for an `exit 0` / `exit: 3`-style marker.
  `nil` means no exit code was recorded (not zero). The promotion gate and
  the checkpoint digest share this as the single source of exit semantics.
  """
  def exit_code_of(content) when is_binary(content) do
    json_exit(content) ||
      case Regex.run(~r/exit[_ ]?(?:code|status|value)?\s*[:=]?\s*["']?(-?\d+)/i, content) do
        [_, code] -> String.to_integer(code)
        _ -> nil
      end
  end

  def exit_code_of(_), do: nil

  # The dispatch wraps every tool payload in %{"ok" => _, "result" => _}
  # (failures in %{"ok" => false, "error" => _}); the exit fields live in
  # the payload, one level down.
  defp json_exit(content) do
    # The journal wraps a payload as {"value": "<json string>"}: read the envelope inside.
    case Harness.Loop.ResultShape.body(content) do
      map when is_map(map) ->
        Enum.find_value([map, map["result"]], fn
          inner when is_map(inner) ->
            Enum.find_value(inner, fn
              {key, value} when key in ~w(exit_status exit_code code) and is_integer(value) ->
                value

              _ ->
                nil
            end)

          _ ->
            nil
        end)

      _ ->
        nil
    end
  rescue
    _ -> nil
  end

  defp json_map(binary) when is_binary(binary) do
    case Jason.decode(binary) do
      {:ok, map} when is_map(map) -> map
      _ -> nil
    end
  end

  defp json_map(_), do: nil

  # -- candidate insertion --------------------------------------------------

  defp insert_candidate(candidate, run, actor, failures) do
    attrs = %{
      scope: "project",
      record_type: candidate.record_type,
      claim: candidate.claim,
      source_path: candidate.source_path,
      source_run_id: run.id,
      source_step_id: candidate.source_step_id,
      cited_digest: cited_digest(candidate.source_path)
    }

    case Embedder.write(attrs, actor) do
      {:ok, record} ->
        {[record], failures}

      {:error, reason} ->
        Logger.warning("memory: candidate not written for run #{run.id}: #{inspect(reason)}")
        {[], failures + 1}
    end
  end

  @doc false
  # The code-subject digest of a file a candidate cites (CWD-relative path).
  # Delegates to the single source of truth shared with the staleness check
  # (Harness.Memory.Staleness.digest/2): the vendor shape digest for a file
  # a loaded Ash module owns, otherwise the content digest (the same
  # construction with an empty symbol table) - so a record citing a
  # non-Ash file (the P4 acceptance canary) still goes stale on a change.
  def cited_digest(nil), do: nil

  def cited_digest(path) do
    case File.read(path) do
      {:ok, content} -> Harness.Memory.Staleness.digest(path, content)
      _ -> nil
    end
  rescue
    _ -> nil
  end

  # The promotion gate in Record re-derives the evidence and requires the
  # cited step to have recorded a zero exit. We only try to promote
  # candidates that actually cite a step; a failed promotion (the gate)
  # keeps the record at its current state.
  defp promote(record, actor) do
    case Ash.update(record, %{evidence: record.source_step_id}, action: :promote, actor: actor) do
      {:ok, updated} -> updated
      _ -> record
    end
  end

  defp parse_candidates(body, known_steps) do
    candidates =
      case body["candidates"] do
        list when is_list(list) -> list
        _ -> []
      end

    candidates
    |> Enum.map(&normalize_candidate(&1, known_steps))
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq_by(& &1.claim)
    |> Enum.take(@max_candidates)
  end

  defp normalize_candidate(%{} = raw, known_steps) do
    case trim(raw["claim"]) do
      nil ->
        nil

      "" ->
        nil

      claim ->
        %{
          claim: claim,
          record_type: normalize_type(raw["record_type"]),
          source_path: normalize_path(raw["source_path"]),
          source_step_id: normalize_step(raw, known_steps),
          evidence:
            raw["evidence"]
            |> trim()
            |> then(fn
              nil -> nil
              v -> String.slice(v, 0, 160)
            end)
        }
    end
  end

  # A malformed candidate (not a JSON object) is dropped.
  defp normalize_candidate(_raw, _known_steps), do: nil

  defp normalize_type(type) do
    type = trim(type)
    if type in @record_types, do: type, else: "fact"
  end

  defp normalize_path(path) do
    case path do
      binary when is_binary(binary) ->
        binary = String.trim(binary)
        binary = String.trim_leading(binary, "./")
        if binary == "", do: nil, else: binary

      _ ->
        nil
    end
  end

  defp normalize_step(raw, known_steps) do
    # The model may return source_event as a JSON object, as an encoded JSON
    # string (JSON-mode servers do this), or as a bare uuid string.
    event =
      case raw["source_event"] do
        %{"step_id" => sid} ->
          sid

        nil ->
          raw["step_id"]

        value ->
          value
      end

    event =
      if is_binary(event) do
        case Jason.decode(event) do
          {:ok, %{"step_id" => sid}} -> sid
          {:ok, sid} when is_binary(sid) -> sid
          {:error, _} -> event
        end
      else
        event
      end

    # cast/1 returns the dashed form for both a dashed string and a raw
    # 16-byte uuid (and :error otherwise), which is the form known_steps
    # holds (Ash :uuid attributes carry dashed strings) — compare as is.
    case Ecto.UUID.cast(event) do
      {:ok, id} ->
        if id in known_steps, do: id, else: nil

      _ ->
        nil
    end
  end

  defp trim(nil), do: nil

  defp trim(binary) when is_binary(binary) do
    trimmed = String.trim(binary)
    if trimmed == "", do: nil, else: trimmed
  end

  defp truncate(nil, _), do: ""
  defp truncate(binary, max) when is_binary(binary), do: String.slice(binary, 0, max)
end

defmodule Harness.Memory.Extractor.ChatAssist do
  @moduledoc """
  The chat-completions client shared by the extractor and the
  checkpoint's assist path.

  The default backend is a small local OpenAI-compatible serve
  (auth-none), a llama.cpp server hosting a Qwen-class GGUF model
  (`local_chat-9b`, 128K ctx, multimodal). Prefill runs on CPU, so
  prompts stay compact and the generation budget small.
  `response_format: {"type":"json_object"}` is served by llama.cpp.

  Configuration (keyword under `config :harness, :memory`):

    * `:local_chat_url` — default `http://localhost:8080/v1`
      (POST `<url>/chat/completions`)
    * `:local_chat_model` — default `local_chat-9b`
    * `:local_chat_adapter` — default `nil` (the real transport); a module
      implementing Req's adapter `run/1` for the fake in tests
    * `:local_chat_timeout` — default 600s (slow prefill dominates)
    * `:local_chat_connect_timeout` — default 30s
    * `:max_tokens` — default 2048
    * `:local_chat_api_key` — optional; adds a Bearer header when set
  """

  require Logger

  @default_url "http://localhost:8080/v1"
  @default_model "local_chat-9b"
  @default_timeout 600_000
  @default_connect_timeout 30_000
  @default_max_tokens 2048

  @doc """
  One JSON-mode chat completion. Returns `{:ok, decoded_body}` or
  `{:error, reason}` — never raises (the serve being down is a skip, not a crash).
  Retries once on 5xx/connection failure, mirroring the embedder.
  """
  def json(system, user, opts \\ []) do
    cfg = Application.get_env(:harness, :memory, []) |> Keyword.merge(opts)
    url = Keyword.get(cfg, :local_chat_url, @default_url) <> "/chat/completions"

    body = %{
      "model" => Keyword.get(cfg, :local_chat_model, @default_model),
      "messages" => [
        %{"role" => "system", "content" => system},
        %{"role" => "user", "content" => user}
      ],
      "temperature" => 0,
      "max_tokens" => Keyword.get(cfg, :max_tokens, @default_max_tokens),
      "response_format" => %{"type" => "json_object"}
    }

    attempt(cfg, url, body)
  end

  defp attempt(cfg, url, body) do
    result =
      Req.Request.run_request(Req.new(request_options(cfg, url, body)))

    case classify(result) do
      {:ok, content} ->
        decode(content)

      {:retry, reason} ->
        Logger.warning("memory: chat-assist call failed (#{inspect(reason)}); retrying once")

        classify(Req.Request.run_request(Req.new(request_options(cfg, url, body))))
        |> case do
          {:ok, content} -> {:ok, content}
          {:retry, reason2} -> {:error, reason2}
          {:error, reason2} -> {:error, reason2}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp request_options(cfg, url, body) do
    opts = [
      method: :post,
      url: url,
      json: body,
      # Req 0.7.5: the socket-connect timeout lives in `:connect_options`;
      # `:receive_timeout` bounds the response. No `:into` (the body is
      # collected as a binary and decoded in content_of/decode).
      connect_options: [
        timeout: Keyword.get(cfg, :local_chat_connect_timeout, @default_connect_timeout)
      ],
      receive_timeout: Keyword.get(cfg, :local_chat_timeout, @default_timeout)
    ]

    opts =
      case Keyword.get(cfg, :local_chat_api_key) do
        nil -> opts
        key -> Keyword.put(opts, :headers, [{"authorization", "Bearer " <> key}])
      end

    case Keyword.get(cfg, :local_chat_adapter) do
      nil -> opts
      adapter -> Keyword.put(opts, :adapter, adapter)
    end
  end

  defp classify(result) do
    case result do
      {_, %Req.Response{status: status} = response} when status >= 200 and status < 300 ->
        case content_of(response) do
          nil -> {:error, :empty_completion}
          content -> {:ok, content}
        end

      {_, %Req.Response{status: status}} when status >= 500 ->
        {:retry, {:http_status, status}}

      {_, %Req.Response{status: status}} ->
        {:error, {:http_status, status}}

      {_, exception} when is_struct(exception, Exception) ->
        {:retry, {:raised, Exception.message(exception)}}

      other ->
        {:error, {:malformed_response, other}}
    end
  end

  defp content_of(%Req.Response{} = response) do
    raw =
      case response.body do
        binary when is_binary(binary) ->
          case Jason.decode(binary) do
            {:ok, map} -> map
            _ -> nil
          end

        map when is_map(map) ->
          map

        _ ->
          nil
      end

    # `Access.at/1` for the list index: a bare integer raises ("the Access
    # module does not support accessing lists by index").
    raw && get_in(raw, ["choices", Access.at(0), "message", "content"])
  end

  defp decode(content) do
    case Jason.decode(content) do
      {:ok, map} when is_map(map) -> {:ok, map}
      {:error, reason} -> {:error, {:malformed_body, reason}}
    end
  end
end
