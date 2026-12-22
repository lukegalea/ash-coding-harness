defmodule Fixture.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    Supervisor.start_link([Fixture.Repo], strategy: :one_for_one, name: Fixture.Supervisor)
  end
end
