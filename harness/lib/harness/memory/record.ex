defmodule Harness.Memory.Record do
  @moduledoc """
  A durable unit of harness memory: one claim with its provenance and an
  optional embedding (`vector(1024)`, pgvector) for semantic search.

  ## Shape

  `scope` (project|person|workspace), `record_type` (command|fact|gotcha|
  preference|checkpoint|...), `claim` (the text), `source_path` (file the
  claim cites), `source_run_id`/`source_step_id` (the journal event — plain
  uuid columns by design: the journal rows are immutable facts, a bare uuid
  is the honest join; no reference relationship), `verification_status`
  (proposed|verified|rejected), `model_identity` (which embedding model
  produced the vector), `embedding`, `cited_digest` (the code-subject digest
  of a cited file, for staleness), `superseded_by` (self pointer), and
  `verified_at`.

  ## Actions

  * `create` — the governed write effect (a write to the harness's own data:
    `kind: :edit`, not approval-worthy under `:small_team`). Sensitive input:
    the claim text.
  * `promote` — `proposed -> verified`, gated by a deterministic rule on the
    `:evidence` argument: the evidence must be the uuid of a journal step
    that records a zero exit code, and it must be the record's source step.
    An unsatisfiable rule is a no-op (the record stays proposed): a model
    proposes, only evidence or the owner verifies.
  * `reject` — mark rejected (owner decision).
  * `supersede` — point at the record that replaces this one.
  * `re_embed` — owner-run maintenance (the `mix harness.memory.reembed_all`
    path): replace the embedding + model identity after the embedder model
    changes.

  Writes go through `Harness.Memory.Embedder.write!/2`, which enforces the
  identity guard: a record whose `model_identity` differs from the
  currently configured embedder model is refused (a mixed-identity index is
  a poisoned cosine space).
  """
  require Ash.Query

  use Ash.Resource,
    domain: Harness.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshAgent.Effects]

  # GAP: the proposed -> verified | rejected machine below (and `superseded_by`) is a
  # hand-rolled proposal. The shared proposal fragment (working name `ash_proposal`,
  # not yet published) is where it belongs; adopt it here when it exists.
  postgres do
    table("memory_records")
    repo(Harness.Repo)
  end

  attributes do
    uuid_primary_key(:id)

    attribute :scope, :string do
      public?(true)
      writable?(true)
      allow_nil?(false)
      default("project")
      constraints(max_length: 64)
      description("Whose memory this is: project | person | workspace.")
    end

    attribute :record_type, :string do
      public?(true)
      writable?(true)
      allow_nil?(false)
      # Open-ended on purpose (the contract's "checkpoint|..."): v1 kinds are
      # command, fact, gotcha, preference, checkpoint; a new kind is a value,
      # not a migration.
      description("The kind of claim: command | fact | gotcha | preference | checkpoint | ...")
    end

    attribute :claim, :string do
      public?(true)
      writable?(true)
      allow_nil?(false)
      sensitive?(true)
      description("The claim itself.")
    end

    attribute :source_path, :string do
      public?(true)
      writable?(true)
      allow_nil?(true)
      description("The file the claim cites, if any.")
    end

    attribute :source_run_id, :uuid do
      public?(true)
      writable?(true)
      allow_nil?(true)
      description("The run the claim came from (plain uuid: the journal is the source of truth).")
    end

    attribute :source_step_id, :uuid do
      public?(true)
      writable?(true)
      allow_nil?(true)

      description(
        "The step the claim came from (plain uuid: the journal is the source of truth)."
      )
    end

    attribute :verification_status, :atom do
      public?(true)
      writable?(true)
      allow_nil?(false)
      default(:proposed)
      constraints(one_of: [:proposed, :verified, :rejected])
      description("proposed until evidence or the owner says otherwise.")
    end

    attribute :model_identity, :string do
      public?(true)
      writable?(true)
      allow_nil?(true)
      description("The embedding model that produced `embedding`.")
    end

    attribute :embedding, :vector do
      public?(true)
      writable?(true)
      allow_nil?(true)
      constraints(dimensions: 1024)
      description("The claim's embedding, or nil until embedded.")
    end

    attribute :cited_digest, :string do
      public?(true)
      writable?(true)
      allow_nil?(true)
      description("The code-subject digest of a cited file, for staleness checks.")
    end

    attribute :superseded_by, :uuid do
      public?(true)
      writable?(true)
      allow_nil?(true)
      description("The record that replaced this one, if any.")
    end

    attribute :verified_at, :utc_datetime do
      public?(true)
      writable?(false)
      allow_nil?(true)
      description("When the record was promoted to verified.")
    end
  end

  actions do
    defaults([:read])

    create :create do
      description("Create a memory record (governed write effect).")

      accept([
        :scope,
        :record_type,
        :claim,
        :source_path,
        :source_run_id,
        :source_step_id,
        :verification_status,
        :model_identity,
        :embedding,
        :cited_digest,
        :superseded_by
      ])
    end

    update :promote do
      description("""
      Verify a proposed record: the evidence must be the uuid of a journal
      step that records a zero exit code, and of the record's source step.
      An unsatisfiable rule is a no-op — the record stays proposed.
      """)

      # The gate reads the step journal, which a transaction cannot hold open.
      require_atomic?(false)

      argument :evidence, :string do
        description("The verifying step's id (uuid).")
        allow_nil?(false)
      end

      change(fn changes, _context ->
        case promotion_gate(changes) do
          :promote ->
            changes
            |> Ash.Changeset.force_change_attributes(%{
              verification_status: :verified,
              verified_at: DateTime.utc_now()
            })

          :keep ->
            changes
        end
      end)
    end

    update :reject do
      description("Mark a proposed record rejected.")

      # Function changes are opaque to Ash's atomicity analysis.
      require_atomic?(false)

      change(fn changes, _context ->
        changes
        |> Ash.Changeset.force_change_attributes(%{verification_status: :rejected})
      end)
    end

    update :supersede do
      description("Point at the record that replaces this one.")
      accept([:superseded_by])
    end

    update :re_embed do
      description("""
      Owner-run maintenance: replace the embedding and the model identity
      after the embedder model changes.
      """)

      accept([:embedding, :model_identity])
    end
  end

  effects do
    action(:create, kind: :edit, destructive?: false, open_world?: false)
    action(:promote, kind: :edit, destructive?: false, open_world?: false)
    action(:reject, kind: :edit, destructive?: false, open_world?: false)
    action(:supersede, kind: :edit, destructive?: false, open_world?: false)
    action(:re_embed, kind: :edit, destructive?: false, open_world?: false)
  end

  policies do
    policy do
      description("owners manage memory")
      authorize_if(actor_attribute_equals(:roles, ["owner"]))
    end
  end

  ## The deterministic promotion rule

  # A record is promoted only on positive, checkable evidence: the evidence
  # argument is a journal step that (a) is the record's own source step,
  # (b) exists, and (c) is a tool step whose result records a zero exit
  # code. Anything else (missing step, non-zero exit, no exit recorded,
  # mismatched source, or a record that is not proposed) stays as it is.
  defp promotion_gate(changes) do
    record = changes.data
    evidence = Ash.Changeset.get_argument(changes, :evidence)

    cond do
      record.verification_status != :proposed ->
        :keep

      Ecto.UUID.cast(evidence) == :error ->
        :keep

      not is_nil(record.source_step_id) and record.source_step_id != evidence ->
        :keep

      true ->
        case Harness.Execution.Step
             |> Ash.Query.new()
             |> Ash.Query.filter(id == ^evidence)
             |> Ash.read_one(authorize?: false) do
          {:ok, step} ->
            if step_records_success?(step), do: :promote, else: :keep

          _ ->
            :keep
        end
    end
  end

  # The tool's result lands in the step's parts as a `tool_result` part with
  # its output as text; a zero exit code is the success evidence.
  defp step_records_success?(%{role: :tool, parts: parts}) do
    Enum.any?(parts || [], fn
      %{"type" => "tool_result", "content" => content} when is_binary(content) ->
        exit_zero?(content)

      _ ->
        false
    end)
  end

  defp step_records_success?(_step), do: false

  # Shared parser (with the extractor/checkpoint digest): the dispatch
  # envelope's integer exit fields win, then the text marker. `nil` (no
  # exit recorded) is not a zero.
  defp exit_zero?(content) do
    Harness.Memory.Extractor.exit_code_of(content) == 0
  end
end
