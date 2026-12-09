defmodule Harness.Memory.Staleness do
  @moduledoc """
  Staleness of a memory record against the current state of the file it
  cites.

  A record that cites a code file carries `cited_digest`: the
  code-subject digest of `source_path` as it was when the record was
  written. `stale?/2` answers: *is the record still consistent with the
  file it cites?*

  ## The rule (pin, 2026-11-15)

  * `cited_digest` nil -> `false` (nothing was ever cited to go stale
    against).
  * `cited_digest` set + `source_path` present + the file exists ->
    recompute the digest and compare: different -> `true`, equal ->
    `false`.
  * `cited_digest` set + the file is gone (or unreadable) -> `true`.
  * `cited_digest` set + `source_path` nil -> `false`: the record is
    malformed, but there is no cited file whose state changed or
    disappeared, which is what staleness measures.

  `source_path` is CWD-relative to `harness/` (the vendor shape
  `Path.expand`s; all P4 acceptance components run from `harness/`).

  ## The digest

  `digest/2` is the single source of truth for the code-subject digest of
  a file, shared by the write side (the extractor sets `cited_digest`
  from it) and this check:

  * when a loaded Ash module owns the file, it is the vendor
    `AshAgentTools.Edit.Support.shape/1` digest — SHA-256 over the file
    identity (`file:<absolute path>`), the raw content bytes
    (`content:<bytes>`), and the module's source-annotated symbol table
    (`name_path@line` per symbol), joined with newlines. The same digest
    the `ash_edit` guard checks: a record goes stale exactly when the
    edit support would refuse an edit.
  * when no loaded module owns the file, `shape/1` returns `nil` and the
    digest is the identical construction with an empty symbol table —
    byte-identical to the vendor's zero-symbol output, so the result is
    the same whether or not the owning module happens to be loaded.

  ## fs_reader

  `stale?/2` is pure: the file is read through the injected `fs_reader`
  (default `&File.read!/1`), which must return the file content or raise
  (a raising reader means gone/unreadable). For files a loaded module
  owns, the vendor `shape/1` re-reads the file itself; the injected
  reader is authoritative for the existence check that gates it, so a
  racy reader cannot crash the caller.
  """

  @default_reader &File.read!/1

  @doc """
  Is the record stale against its cited file?

  `record` needs only `:cited_digest` and `:source_path` (a
  `%Harness.Memory.Record{}` or any map with those keys). `fs_reader` is
  a 0-arity-of-1 function returning the file content (default
  `&File.read!/1`); a raise is treated as the file being gone.
  """
  def stale?(record, fs_reader \\ @default_reader)

  def stale?(%{cited_digest: nil}, _fs_reader), do: false

  def stale?(%{cited_digest: cited} = record, fs_reader) when is_binary(cited) do
    path = Map.get(record, :source_path)
    check(path, cited, fs_reader)
  end

  def stale?(_record, _fs_reader), do: false

  @doc """
  The code-subject digest of a file: the vendor shape digest when a loaded
  Ash module owns the file, otherwise the content digest (the same
  construction with an empty symbol table — see the moduledoc).

  `content` is the file's current content (the caller supplies it —
  `stale?/2` reads it through the injected `fs_reader`).
  """
  def digest(path, content) when is_binary(path) do
    case AshAgentTools.Edit.Support.shape(path) do
      %{digest: digest} ->
        digest

      nil ->
        content_digest(path, content)
    end
  end

  defp check(nil, _cited, _fs_reader) do
    false
  end

  defp check(path, cited, fs_reader) do
    case safe_read(path, fs_reader) do
      :gone ->
        true

      {:ok, content} ->
        digest(path, content) != cited
    end
  end

  # The reader is the source of truth for existence; any raise (File.Error
  # from the default File.read!, or the test's own gone signal) means the
  # file cannot be read.
  defp safe_read(path, fs_reader) do
    {:ok, fs_reader.(path)}
  rescue
    _e -> :gone
  end

  # The vendor construction with an empty symbol table: "file:" + absolute
  # path, "content:" + raw bytes, newline-joined, SHA-256, lowercase hex.
  # Byte-identical to `AshAgentTools.Edit.Support.shape/1` for a
  # zero-symbol module.
  defp content_digest(path, content) do
    # Explicit call, no pipe: `:crypto.hash/2` is (type, data). Piping the
    # string puts it *first* — as the type — with :sha256 as the data, an
    # `iolist_to_binary(:sha256)` crash (found by StalenessTest).
    text = "file:" <> Path.expand(path) <> "\ncontent:" <> content

    :crypto.hash(:sha256, text)
    |> Base.encode16(case: :lower)
  end
end
