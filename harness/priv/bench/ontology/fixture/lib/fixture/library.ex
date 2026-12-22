defmodule Fixture.Library do
  @moduledoc "The modelled types: tools a lending library holds, and their loans."
  use Ash.Domain

  resources do
    resource Fixture.Library.Tool do
      define(:project_tool, action: :project)
      define(:list_tools, action: :read)
    end

    resource Fixture.Library.Loan do
      define(:project_loan, action: :project)
      define(:list_loans, action: :read)
    end
  end
end
