defmodule Harness.Loop.Context do
  @moduledoc """
  The harness's part of the pre-model seam: the workspace's project rules.

  `prepare/3` runs inside `Harness.AI.GuardedReqLLM.stream_text/3`, on every model
  call of a run. The workspace's `AGENTS.md` files (repo root, then `harness/`),
  capped, become part of the system message, appended to the version's own system
  message (the chat template takes one). The text is read once per run and is
  identical on every call, so the cached prefix is unchanged.

  Folding a long conversation, the loop and stall guards, steering and fail-fast
  are the package's (`AshAgent.Loop`, reached through
  `Harness.AgentRuntime.prepare_messages/2`). They need no system message, so they
  run one step earlier, on the run's conversation. Project rules, the economy
  prompt and memory stay here: they are this host's.

  Best-effort: a failure returns the messages unchanged.
  """
  require Logger

  @rules_cap 6_000

  @doc "The messages for this call (see the moduledoc). Never raises."
  @spec prepare([map()], term(), term()) :: [map()]
  def prepare(messages, _model, caller) when is_list(messages) do
    messages |> with_rules(Harness.Telemetry.run_id_of_caller(caller))
  rescue
    error ->
      Logger.warning("loop context: prepare failed: #{Exception.message(error)}")
      messages
  end

  def prepare(messages, _model, _caller), do: messages

  # --- 1. project rules ------------------------------------------------------

  defp with_rules(messages, nil), do: messages

  defp with_rules(messages, run_id) do
    case Harness.Loop.Verdicts.rules(run_id, fn -> rules_text(run_id) end) do
      "" ->
        messages

      rules ->
        # Qwen-family chat templates accept a system message only at index 0,
        # so the rules join the first system message rather than adding one.
        case messages do
          [%{role: :system, content: content} = first | rest] ->
            [%{first | content: append_text(content, "\n\n" <> rules)} | rest]

          _ ->
            [ReqLLM.Context.system(rules) | messages]
        end
    end
  end

  @doc false
  # Public for tests.
  def rules_text(run_id) do
    case workspace_path(run_id) do
      nil -> ""
      path -> rules_from(path)
    end
  end

  @doc false
  # Public for tests: the capped AGENTS.md section of a workspace.
  def rules_from(path) do
    sections =
      for rel <- ["AGENTS.md", "harness/AGENTS.md"],
          file = Path.join(path, rel),
          File.regular?(file),
          {:ok, body} = File.read(file) do
        "## #{rel}\n\n" <> String.trim(body)
      end

    case sections do
      [] ->
        ""

      _ ->
        body = Enum.join(sections, "\n\n")

        body =
          if String.length(body) > @rules_cap,
            do: String.slice(body, 0, @rules_cap) <> "\n[project rules truncated]",
            else: body

        "<project-rules>\nThe repository's agent rules (AGENTS.md). Follow them where they apply to " <>
          "your task.\n\n" <> body <> "\n</project-rules>"
    end
  end

  defp workspace_path(run_id) do
    require Ash.Query

    with {:ok, [run]} <-
           Harness.Execution.Run
           |> Ash.Query.filter(id == ^run_id)
           |> Ash.read(authorize?: false),
         "Harness.Mission.Workspace" <- run.subject_type,
         {:ok, [ws]} <-
           Harness.Mission.Workspace
           |> Ash.Query.filter(id == ^run.subject_id)
           |> Ash.read(authorize?: false) do
      ws.path
    else
      _ -> nil
    end
  rescue
    _ -> nil
  end

  # --- helpers ---------------------------------------------------------------

  defp append_text(content, extra) when is_binary(content), do: content <> extra

  defp append_text(parts, extra) when is_list(parts),
    do: parts ++ [ReqLLM.Message.ContentPart.text(extra)]

  defp append_text(_, extra), do: extra
end
