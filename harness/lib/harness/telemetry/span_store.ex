defmodule Harness.Telemetry.SpanStore do
  @moduledoc """
  The span store's own domain.

  Kept apart from `Harness.Domain` so the capture never observes its own
  writes: its Ash events are `[:ash, :span_store, ...]` (the default short
  name of this module), which
  `Harness.Telemetry` does not attach to (and it also skips any event whose
  metadata names this domain).
  """
  use Ash.Domain

  resources do
    resource(Harness.Telemetry.Span)
  end
end
