defmodule Harness.Events.Event do
  @moduledoc """
  One thing a run did, as published on `Harness.PubSub` (see `Harness.Events`).

  `kind` is `:run`, `:step`, `:tool_call`, `:objection`, `:checkpoint` or `:workspace`. `id` is the
  row it describes. `data` holds small facts about it and never a tool's arguments or result: a
  subscriber that wants those reads the row by `id`.
  """

  @type kind :: :run | :step | :tool_call | :objection | :checkpoint | :workspace

  @enforce_keys [:kind, :id]
  defstruct [:kind, :id, :run_id, :mission_id, :workspace_id, :at, data: %{}]

  @type t :: %__MODULE__{
          kind: kind(),
          id: String.t(),
          run_id: String.t() | nil,
          mission_id: String.t() | nil,
          workspace_id: String.t() | nil,
          at: DateTime.t() | nil,
          data: map()
        }
end
