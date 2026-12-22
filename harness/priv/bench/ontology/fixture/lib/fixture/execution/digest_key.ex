defmodule Fixture.Execution.DigestKey do
  @moduledoc """
  The key invocation argument digests are taken under (`AshAgent.DigestKey`):
  `FIXTURE_DIGEST_KEY`, or a fixed key for a local run.
  """
  @behaviour AshAgent.DigestKey

  @impl true
  def digest_key(_invocation),
    do: {:ok, Application.get_env(:fixture, __MODULE__, [])[:key] || "fixture-digest-key"}
end
