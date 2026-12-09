defmodule Harness.Execution.DigestKey do
  @moduledoc """
  The HMAC key invocation argument digests are taken under.

  A single static key for the local harness (config); the label is a
  versioned constant, so a key rotation invalidates every unexpired digest
  at once.
  """
  @behaviour AshAgent.DigestKey

  @label "harness/invocation/args_digest/v1"

  @impl true
  def digest_key(_invocation) do
    key = Application.get_env(:harness, __MODULE__, []) |> Keyword.get(:key)

    if is_binary(key) do
      {:ok, :crypto.mac(:hmac, :sha256, key, @label)}
    else
      {:error, :no_digest_key}
    end
  end
end
