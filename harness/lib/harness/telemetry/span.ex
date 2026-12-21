defmodule Harness.Telemetry.Span do
  @moduledoc """
  One finished span, in OpenTelemetry's shape.

  `trace_id` is 32 lowercase hex characters and `span_id` 16, as in a W3C
  `traceparent`. Times are microseconds since the Unix epoch. Attribute
  names follow the OpenTelemetry GenAI semantic conventions where one
  exists (`gen_ai.usage.input_tokens`, ...); everything else is namespaced
  by its source (`ash.*`, `reactor.*`, `harness.*`).

  The attributes and actions are the `AshAgent.Span` fragment's. Written only by
  `Harness.Telemetry.Writer` in batches; never updated.
  """
  use Ash.Resource,
    domain: Harness.Telemetry.SpanStore,
    data_layer: AshPostgres.DataLayer,
    fragments: [AshAgent.Span]

  postgres do
    table("telemetry_spans")
    repo(Harness.Repo)

    custom_indexes do
      index([:trace_id])
      index([:name, :start_us])
    end
  end
end
