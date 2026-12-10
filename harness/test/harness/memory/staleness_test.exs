defmodule Harness.Memory.StalenessTest do
  @moduledoc """
  Staleness rule against a tmp-dir filesystem (the injected `fs_reader`):
  digest equal -> fresh, file changed -> stale, file gone -> stale, no
  cited digest -> never stale. No database, no network.
  """
  use ExUnit.Case, async: true

  alias Harness.Memory.Staleness

  setup do
    dir = Harness.TestTmp.dir("p4_staleness")
    File.mkdir_p!(dir)

    on_exit(fn -> rm_rf(dir) end)

    %{dir: dir}
  end

  # Elixir 1.20 has no recursive File.rmdir: walk, remove entries, rmdir.
  defp rm_rf(dir) do
    case File.ls(dir) do
      {:ok, entries} ->
        for entry <- entries do
          path = Path.join(dir, entry)
          if File.dir?(path), do: rm_rf(path)
          File.rm(path)
        end

        File.rmdir(dir)

      {:error, _} ->
        :ok
    end
  end

  defp put(dir, name, content) do
    path = Path.join(dir, name)
    File.write!(path, content)
    path
  end

  # The default reader (&File.read!/1) is the production one: it reads the
  # real file the record cites and raises File.Error when the file is gone.
  test "no cited digest: never stale, file state irrelevant", %{dir: dir} do
    path = put(dir, "cited.ex", "def a, do: 1\n")

    record = %{cited_digest: nil, source_path: path}

    assert Staleness.stale?(record) == false

    File.rm!(path)

    assert Staleness.stale?(record) == false
  end

  test "digest equal: fresh", %{dir: dir} do
    content = "def a, do: 1\n"
    path = put(dir, "cited.ex", content)

    record = %{cited_digest: Staleness.digest(path, content), source_path: path}

    assert Staleness.stale?(record) == false
  end

  test "file changed: stale", %{dir: dir} do
    content = "def a, do: 1\n"
    path = put(dir, "cited.ex", content)
    record = %{cited_digest: Staleness.digest(path, content), source_path: path}

    File.write!(path, content <> "# touched\n")

    assert Staleness.stale?(record) == true
  end

  test "file gone: stale", %{dir: dir} do
    content = "def a, do: 1\n"
    path = put(dir, "cited.ex", content)
    record = %{cited_digest: Staleness.digest(path, content), source_path: path}

    File.rm!(path)

    assert Staleness.stale?(record) == true
  end

  test "a digest set without a source_path: nothing to track, not stale", %{dir: _dir} do
    record = %{
      cited_digest: Base.encode16(:crypto.hash(:sha256, "x"), case: :lower),
      source_path: nil
    }

    assert Staleness.stale?(record) == false
  end

  test "the digest is stable for equal content and differs for changed content", %{dir: dir} do
    path = put(dir, "cited.ex", "def a, do: 1\n")

    d1 = Staleness.digest(path, File.read!(path))
    d2 = Staleness.digest(path, File.read!(path))

    assert d1 == d2
    assert d1 != Staleness.digest(path, File.read!(path) <> "# touched\n")
  end
end
