defmodule Harness.Telemetry.Span do
  @moduledoc """
  One finished span, in OpenTelemetry's shape.

  `trace_id` is 32 lowercase hex characters and `span_id` 16, as in a W3C
  `traceparent`. Times are microseconds since the Unix epoch. Attribute
  names follow the OpenTelemetry GenAI semantic conventions where one
  exists (`gen_ai.usage.input_tokens`, ...); everything else is namespaced
  by its source (`ash.*`, `reactor.*`, `harness.*`).

  Written only by `Harness.Telemetry.Writer` in batches; never updated.

  # GAP: span store/capture belongs in an ash_agent fragment (AGT ticket)
  """
  use Ash.Resource,
    domain: Harness.Telemetry.SpanStore,
    data_layer: AshPostgres.DataLayer

  postgres do
    table("telemetry_spans")
    repo(Harness.Repo)

    custom_indexes do
      index([:trace_id])
      index([:name, :start_us])
    end
  end

  attributes do
    uuid_primary_key(:id)

    attribute :trace_id, :string do
      public?(true)
      allow_nil?(false)
      constraints(max_length: 32)
    end

    attribute :span_id, :string do
      public?(true)
      allow_nil?(false)
      constraints(max_length: 16)
    end

    attribute :parent_span_id, :string do
      public?(true)
      constraints(max_length: 16)
    end

    attribute :name, :string do
      public?(true)
      allow_nil?(false)
      constraints(max_length: 255)
    end

    attribute :kind, :atom do
      public?(true)
      allow_nil?(false)
      default(:internal)
      constraints(one_of: [:internal, :client, :server, :producer, :consumer])
    end

    attribute :start_us, :integer do
      public?(true)
      allow_nil?(false)
    end

    attribute :end_us, :integer do
      public?(true)
      allow_nil?(false)
    end

    attribute :status, :atom do
      public?(true)
      allow_nil?(false)
      default(:ok)
      constraints(one_of: [:ok, :error, :unset])
    end

    attribute :attributes, :map do
      public?(true)
      allow_nil?(false)
      default(%{})
    end
  end

  actions do
    defaults([:read])

    create :record do
      accept([
        :trace_id,
        :span_id,
        :parent_span_id,
        :name,
        :kind,
        :start_us,
        :end_us,
        :status,
        :attributes
      ])
    end

    read :for_trace do
      argument(:trace_id, :string, allow_nil?: false)
      filter(expr(trace_id == ^arg(:trace_id)))
      prepare(build(sort: [start_us: :asc]))
    end
  end
end
