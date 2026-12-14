defmodule Harness.Intent.Record do
  @moduledoc """
  The intent record: the journal unit one deterministic
  decision point — or one explicit discretion fallback — writes.

  One line shape, one surface: every writer emits the record's canonical
  journal-shaped JSON line (`line/1`), and every reader parses that same
  shape (`from_line/1`). The router's mechanism rows, the EditPolicy note
  rows, the self-check clause rows, the fallback rows, the S2 observation
  compiler's rows (`observation.compile`), the S3 induced coder-prompt
  clause rows (`coder_prompt.clause`: one row per applied clause,
  run_id = the published agent version's id), the S4 success-pattern seed
  rows (`success_pattern.seed`: one row per seeded run, mechanism = the
  matched template's goal-shape key, subject = the suggested envelope and
  mechanism distribution as compact JSON), and the command
  catalog's rows (`action.catalog`: one row per `run` call, mechanism =
  the verb, subject = the composed command) — are therefore rows in
  *one* surface, joinable by
  `(decision_point, run_id, seq)`. `from_tool_call/1` projects the
  existing `tool_calls` journal (the apply_edit mechanism tag
  and the `run` verb) into the same rows, so past corpora replay
  without a fire.

  The digest excludes the volatile fields (`run_id`, `seq`, `outcome`) per
  the `Harness.Induction.Record` convention: two evaluations of one
  decision agree in digest. Writers emit best-effort (`emit/1`, a
  telemetry span under the run's trace); a record failure never fails the
  decision it records.
  """

  alias Harness.Induction.Record, as: Ind
  alias Harness.Telemetry

  @enforce_keys [:run_id, :seq, :decision_point]
  defstruct [
    :run_id,
    :seq,
    :decision_point,
    :mechanism,
    :kind,
    :subject,
    :outcome,
    :digest,
    :compiler_version
  ]

  @decision_points ~w(apply_edit.route edit_policy.note self_check.clause discretion.fallback observation.compile coder_prompt.clause success_pattern.seed action.catalog)

  # The points that decide exactly one tool call each: one row per tool
  # call, so they reconcile against the journal and the ratio's pinned
  # denominator counts them. The other points decide no tool call.
  @tool_points ~w(apply_edit.route discretion.fallback action.catalog)

  @kind_atoms %{"effect" => :effect, "observation" => :observation}
  @kinds Map.keys(@kind_atoms)
  @span "intent.record"

  @type t :: %__MODULE__{
          run_id: String.t(),
          seq: pos_integer(),
          decision_point: String.t(),
          mechanism: String.t() | nil,
          kind: :effect | :observation | nil,
          subject: String.t() | nil,
          outcome: :ok | :error | nil,
          digest: String.t() | nil
        }

  @doc "The decision-point vocabulary."
  @spec decision_points() :: [String.t()]
  def decision_points, do: @decision_points

  @doc "The points that decide exactly one tool call each (the ratio's units)."
  @spec tool_points() :: [String.t()]
  def tool_points, do: @tool_points

  @doc """
  Builds a record and stamps its content digest — `decision_point`,
  `mechanism`, `kind` and `subject` only: the volatile fields (`run_id`,
  `seq`, `outcome`) are excluded, per the `Harness.Induction.Record`
  convention. Rejects an unknown decision point or kind.

  `compiler_version` is metadata about the producer, not decision content,
  so it stays out of the digest: the `observation.compile` writer stamps
  its vocabulary version (`Harness.Intent.Observation.version/0`) and bumps
  it on any referent-vocabulary or compilation-rule change; every other
  point leaves it nil.
  """
  @spec build(map()) :: t()
  def build(fields) when is_map(fields) do
    point = str(fields[:decision_point])
    kind = kind_name(fields[:kind])

    unless point in @decision_points,
      do:
        raise(
          ArgumentError,
          "unknown decision_point #{inspect(point)} — valid: #{inspect(@decision_points)}"
        )

    unless is_nil(kind) or kind in @kinds,
      do:
        raise(ArgumentError, "unknown kind #{inspect(fields[:kind])} — valid: #{inspect(@kinds)}")

    kind_atom = kind && Map.fetch!(@kind_atoms, kind)

    %__MODULE__{
      run_id: str(fields[:run_id]),
      seq: fields[:seq] || next_seq(point, str(fields[:run_id])),
      decision_point: point,
      mechanism: str(fields[:mechanism]),
      kind: kind_atom,
      subject: str(fields[:subject]),
      outcome: outcome(fields[:outcome]),
      compiler_version: str(fields[:compiler_version]),
      digest:
        Ind.digest(%{
          decision_point: point,
          mechanism: str(fields[:mechanism]),
          kind: kind_atom,
          subject: str(fields[:subject])
        })
    }
  end

  @doc """
  The record's canonical journal-shaped JSON line (string keys) — the one
  line shape every writer emits and every reader parses.
  """
  @spec line(t()) :: map()
  def line(%__MODULE__{} = r) do
    %{
      "run_id" => r.run_id,
      "seq" => r.seq,
      "decision_point" => r.decision_point,
      "mechanism" => r.mechanism,
      "kind" => r.kind && Atom.to_string(r.kind),
      "subject" => r.subject,
      "outcome" => r.outcome && Atom.to_string(r.outcome),
      "digest" => r.digest,
      "compiler_version" => r.compiler_version
    }
  end

  @doc "Parses one journal-shaped line (string-keyed map, as `line/1` writes it)."
  @spec from_line(map()) :: t()
  def from_line(%{} = line) do
    build(%{
      run_id: line["run_id"],
      seq: line["seq"],
      decision_point: line["decision_point"],
      mechanism: line["mechanism"],
      kind: line["kind"],
      subject: line["subject"],
      outcome: line["outcome"],
      compiler_version: line["compiler_version"]
    })
  end

  @doc """
  Projects one journaled `tool_calls` row into the surface's rows, or nil
  when the row passes no recorded decision point. The apply_edit router's
  point:

    * routed — the mechanism is journaled on the payload;
    * a route *rejection* (`apply_edit_route:`) — the one place a decision
      falls to the model explicitly today (the model re-decides and
      retries) — is `discretion.fallback`, mechanism nil;
    * any other failure — the router *did* decide (a stale digest, an
      unavailable workspace); it stays `apply_edit.route` with outcome
      `:error`. Pre-S1 journals do not record which mechanism a failed
      call took, so `mechanism` is nil there; live rows carry it.
  """
  @spec from_tool_call(map()) :: t() | nil
  def from_tool_call(%{"tool" => "apply_edit"} = row) do
    result = decode(row["result"])
    args = decode(row["args"])
    ok? = result["ok"] == true
    error = result["error"]

    {point, mechanism} =
      cond do
        ok? ->
          {"apply_edit.route", result["result"] && result["result"]["mechanism"]}

        is_binary(error) and String.starts_with?(error, "apply_edit_route:") ->
          {"discretion.fallback", nil}

        true ->
          {"apply_edit.route", nil}
      end

    build(%{
      run_id: row["run_id"],
      seq: row["seq"],
      decision_point: point,
      mechanism: mechanism,
      kind: "effect",
      subject: arg_path(args),
      outcome: if(ok?, do: "ok", else: "error")
    })
  end

  # The command catalog's decision — the model declared
  # `{verb, params}`, the catalog validated, gated and composed. Mechanism
  # = the verb; kind = the verb's effect class (the payload carries it on
  # an executed call); subject = the composed command. A *refused*
  # declaration (`run_contract:`) resolved nothing deterministically — the
  # model re-decides and retries — so, exactly like an `apply_edit_route:`
  # rejection, it is `discretion.fallback` with mechanism nil; the verb and
  # params ride in the subject so the teaching metric still reads them. Raw
  # `shell` rows project nothing here: that fallback is journaled as before
  # and stays the census's gap signal.
  def from_tool_call(%{"tool" => "run"} = row) do
    result = decode(row["result"])
    args = decode(row["args"])
    ok? = result["ok"] == true
    payload = result["result"] || %{}
    verb = args["verb"] || payload["verb"]
    error = result["error"]
    refused? = is_binary(error) and String.starts_with?(error, "run_contract:")

    subject =
      case payload["command"] do
        command when is_binary(command) -> command
        _ when refused? -> Jason.encode!(%{"verb" => verb, "params" => args["params"] || %{}})
        _ -> Jason.encode!(args["params"] || %{})
      end

    kind =
      case payload["effect_class"] do
        class when class in ["effect", "observation"] -> class
        _ -> (ok? && "effect") || nil
      end

    build(%{
      run_id: row["run_id"],
      seq: row["seq"],
      decision_point: if(refused?, do: "discretion.fallback", else: "action.catalog"),
      mechanism: if(refused?, do: nil, else: verb),
      kind: kind,
      subject: subject,
      outcome: if(ok?, do: "ok", else: "error")
    })
  end

  def from_tool_call(_row), do: nil

  @doc """
  Emits the record best-effort: one telemetry span named `#{@span}` whose
  attributes are the record's journal line, under the run's trace (the
  caller's when the run's id is not a trace). A record failure never
  fails the decision it records.
  """
  @spec emit(t()) :: :ok
  def emit(%__MODULE__{} = r) do
    trace = Telemetry.trace_id(%{id: r.run_id}) || Telemetry.current_trace()

    if is_binary(trace) do
      now = System.system_time(:microsecond)

      Telemetry.Writer.record(%{
        trace_id: trace,
        span_id:
          :erlang.unique_integer()
          |> abs()
          |> Integer.to_string(16)
          |> String.pad_leading(16, "0"),
        parent_span_id: nil,
        name: @span,
        kind: :internal,
        start_us: now,
        end_us: now,
        status: if(r.outcome == :error, do: :error, else: :ok),
        attributes: line(r)
      })
    end

    :ok
  rescue
    _ -> :ok
  end

  # --- seq ------------------------------------------------------------------

  # 1-based per (run_id, decision_point), counted in the writer's own
  # table: the join key's third component without touching the decision
  # points themselves. Lost only if the VM dies mid-run — the record is a
  # journal fact, not a correctness mechanism.
  @seq_table :harness_intent_seq

  defp next_seq(point, run_id) do
    ensure_table()
    key = key(point, run_id)
    :ets.update_counter(@seq_table, key, 1, {key, 0})
  rescue
    _ -> nil
  end

  # The table is owned by a detached process that outlives every caller. Created
  # by the first caller itself (a test process, a run's step process), it died with
  # that caller: a concurrent caller's counter vanished mid-run (nil seq, or a seq
  # restarted at 1) — the intent_record_test flake. The loser of a creation race
  # lets its process end; the caller waits until the table exists.
  defp ensure_table do
    if :ets.whereis(@seq_table) == :undefined do
      parent = self()
      ref = make_ref()

      spawn(fn ->
        owner? =
          try do
            :ets.new(@seq_table, [:named_table, :public, :set, read_concurrency: true])
            true
          rescue
            ArgumentError -> false
          end

        send(parent, {ref, :up})
        if owner?, do: Process.sleep(:infinity)
      end)

      receive do
        {^ref, :up} -> :ok
      after
        1_000 -> :ok
      end
    end
  end

  defp key(point, run_id), do: {point, run_id}

  # --- helpers --------------------------------------------------------------

  defp kind_name(nil), do: nil
  defp kind_name(k) when is_atom(k), do: Atom.to_string(k)
  defp kind_name(k) when is_binary(k), do: k

  defp outcome(nil), do: nil
  defp outcome(o) when o in [:ok, :error], do: o
  defp outcome("ok"), do: :ok
  defp outcome("error"), do: :error
  defp outcome(o), do: raise(ArgumentError, "unknown outcome #{inspect(o)}")

  defp str(nil), do: nil
  defp str(v) when is_binary(v), do: v
  defp str(v), do: to_string(v)

  defp decode(nil), do: %{}
  defp decode(text) when is_binary(text), do: Jason.decode(text) |> elem(1)
  defp decode(%{} = m), do: m
  defp decode(_), do: %{}

  # The path the call named, from the journal's raw arguments (bare or
  # wrapped, per the Ash action input the package serializes).
  defp arg_path(%{"path" => path}) when is_binary(path), do: path
  defp arg_path(%{"input" => %{"path" => path}}) when is_binary(path), do: path
  defp arg_path(_), do: nil
end
