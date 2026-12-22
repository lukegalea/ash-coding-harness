defmodule Fixture.Landing do
  @moduledoc """
  Landed source rows, as they arrived, keyed by the source's own keys. No question is
  answered from here: the asker is granted no read on these types.
  """
  use Ash.Domain

  resources do
    resource Fixture.Landing.SourceRecord do
      define(:land, action: :land)
      define(:list_source_records, action: :read)
    end
  end
end
