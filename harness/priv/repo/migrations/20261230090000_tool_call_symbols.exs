defmodule Harness.Repo.Migrations.ToolCallSymbols do
  @moduledoc """
  The vendored `AshAgent.ToolCall` fragment's `symbols` attribute (#123): the code
  symbols an applied edit touched, as the writer claims them. Nil when not
  recorded; the writer leaves it nil rather than cutting a longer list.
  """

  use Ecto.Migration

  def up do
    alter table(:tool_calls) do
      add(:symbols, {:array, :text})
    end
  end

  def down do
    alter table(:tool_calls) do
      remove(:symbols)
    end
  end
end
