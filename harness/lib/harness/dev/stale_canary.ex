defmodule Harness.Dev.StaleCanary do
  @moduledoc """
  P4 acceptance fixture: a file whose content the acceptance touches to
  produce a real staleness event.

  The vendor code-subject digest is content-derived, so appending one
  comment line changes the digest and flips any record that cites this
  file to stale. The P4 acceptance scripts (`priv/p4/*`) are the only
  consumers.

  Do not reference this module from harness code, and do not let the
  content change in ordinary commits: a changed digest would silently
  stale any record citing it.

  The module is a real, no-storage Ash resource on purpose: the pinned
  vendor `Edit.Support.shape/1` resolves the owning module via the
  resource registry and then reads its DSL
  (`Ash.Resource.Info.attributes/1`), which raises on a module that only
  fakes `spark_is/0` (the pre-1.20 workaround). The digest covers the
  file content plus the `id` symbol line, so a touched file still
  changes it.
  """
  use Ash.Resource, domain: nil

  attributes do
    uuid_primary_key(:id)
  end

  actions do
    defaults([:read])
  end
end
