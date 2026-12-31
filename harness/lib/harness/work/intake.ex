defmodule Harness.Work.Intake do
  @moduledoc """
  The door a source system's notification comes in by.

  `webhook/3` is what the HTTP route calls: check the signature against the
  secret named for that system, read the body with that system's adapter, and
  land what it says. Nothing lands unsigned.

  ## Secrets are named, not held

  The environment variable holding each system's signing secret is named in
  `config :harness, :work_webhook_secrets`, a map of system to variable name.
  The value is read from the environment when a notification arrives and is
  never stored. A system with no name configured, or whose variable is unset,
  refuses everything: an intake that cannot check a signature is closed, not
  open.

  ## What comes back

  `{:ok, :landed | :echo | :ignored, info}`, or `{:error, reason}`. An
  unreadable body is an error too, so the route can answer it once instead
  of letting the system retry a notification that will never land.
  """

  alias Harness.Work.{Adapter, Land}

  @adapters %{"plane" => Adapter.Plane, "linear" => Adapter.Linear, "github" => Adapter.GitHub}

  @doc "The systems this intake has an adapter for."
  @spec systems() :: [String.t()]
  def systems, do: Map.keys(@adapters)

  @doc false
  def adapter(system) do
    case Map.fetch(@adapters, system) do
      {:ok, adapter} -> {:ok, adapter}
      :error -> {:error, :unknown_system}
    end
  end

  @doc false
  def config(system), do: Application.get_env(:harness, :work_adapters, %{})[system] || %{}

  @doc false
  def secret(system) do
    case Application.get_env(:harness, :work_webhook_secrets, %{})[system] do
      name when is_binary(name) and name != "" ->
        case System.get_env(name) do
          value when is_binary(value) and value != "" -> {:ok, value}
          _ -> {:error, :not_configured}
        end

      _ ->
        {:error, :not_configured}
    end
  end

  @doc """
  Verifies, reads and lands one notification from `system`.

  `headers` maps a lower-cased header name to its value.
  """
  @spec webhook(String.t(), binary(), %{optional(String.t()) => String.t()}) ::
          {:ok, :landed | :echo | :ignored, map()} | {:error, term()}
  def webhook(system, raw_body, headers) when is_binary(system) and is_binary(raw_body) do
    with {:ok, adapter} <- adapter(system),
         {:ok, secret} <- secret(system),
         :ok <- adapter.verify(raw_body, headers, secret),
         {:ok, payload} <- json(raw_body) do
      case adapter.decode(payload, config(system)) do
        {:ok, fields} -> land(fields)
        {:ignore, reason} -> {:ok, :ignored, %{reason: reason}}
        {:error, reason} -> {:error, {:decode, reason}}
      end
    end
  end

  defp json(raw_body) do
    case Jason.decode(raw_body) do
      {:ok, %{} = payload} -> {:ok, payload}
      _ -> {:error, :bad_json}
    end
  end

  defp land(fields) when is_list(fields) do
    case Land.land(fields) do
      {:ok, %{status: :echo}} ->
        {:ok, :echo, %{}}

      {:ok, landed} ->
        {:ok, :landed,
         %{
           item_id: landed.item.id,
           opened: landed.opened,
           asserted: landed.asserted,
           changed: landed.changed
         }}

      {:error, reason} ->
        {:error, {:land, reason}}
    end
  end
end
