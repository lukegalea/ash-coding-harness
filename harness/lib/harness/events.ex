defmodule Harness.Events do
  @moduledoc """
  What a run does, published as it happens (docs/design/2026-12-21-run-events.md).

  Events go out on `Harness.PubSub` after the write they describe has committed, on these topics:

  | Topic | Carries |
  |---|---|
  | `"harness:runs"` | `:run` events of every run |
  | `"harness:run:<run_id>"` | every event of one run |
  | `"harness:mission:<mission_id>"` | the `:run` and `:step` events of the runs of one mission |
  | `"harness:workspace:<workspace_id>"` | `:workspace` events, and the `:tool_call`, `:objection` and `:checkpoint` events that name the workspace |

  Delivery is at most once and not durable: the rows are the record. A subscriber that joins late
  reads them (the journal and checkpoints are numbered per run) and then follows the topic.

      Harness.Events.subscribe(Harness.Events.run_topic(run_id))
      receive do
        %Harness.Events.Event{kind: :tool_call, data: %{seq: seq, tool: tool}} -> ...
      end
  """

  alias Harness.Events.Event

  @pubsub Harness.PubSub

  @doc "The topic of every run's status changes."
  @spec runs_topic() :: String.t()
  def runs_topic, do: "harness:runs"

  @doc "The topic of one run's events."
  @spec run_topic(String.t()) :: String.t()
  def run_topic(run_id) when is_binary(run_id), do: "harness:run:" <> run_id

  @doc "The topic of the run and step events of one mission's runs."
  @spec mission_topic(String.t()) :: String.t()
  def mission_topic(mission_id) when is_binary(mission_id), do: "harness:mission:" <> mission_id

  @doc "The topic of one workspace's events."
  @spec workspace_topic(String.t()) :: String.t()
  def workspace_topic(workspace_id) when is_binary(workspace_id),
    do: "harness:workspace:" <> workspace_id

  @doc "Subscribes the calling process to `topic`."
  @spec subscribe(String.t()) :: :ok | {:error, term()}
  def subscribe(topic) when is_binary(topic), do: Phoenix.PubSub.subscribe(@pubsub, topic)

  @doc "Stops the calling process's subscription to `topic`."
  @spec unsubscribe(String.t()) :: :ok
  def unsubscribe(topic) when is_binary(topic), do: Phoenix.PubSub.unsubscribe(@pubsub, topic)

  @doc """
  The topics `event` goes to: the run's, the mission's and the workspace's when it names them, and
  for a `:run` event also the topic of every run.
  """
  @spec topics(Event.t()) :: [String.t()]
  def topics(%Event{} = event) do
    [
      event.kind == :run && runs_topic(),
      event.run_id && run_topic(event.run_id),
      event.kind in [:run, :step] && event.mission_id && mission_topic(event.mission_id),
      event.workspace_id && workspace_topic(event.workspace_id)
    ]
    |> Enum.filter(&is_binary/1)
  end

  @doc """
  Publishes `event` on its topics. Never raises and never fails the write it follows: a bus that is
  not running (a script that did not start the application) drops the event.
  """
  @spec broadcast(Event.t()) :: :ok
  def broadcast(%Event{} = event) do
    event = %{event | at: event.at || DateTime.utc_now()}
    Enum.each(topics(event), &Phoenix.PubSub.broadcast(@pubsub, &1, event))
    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end
end
