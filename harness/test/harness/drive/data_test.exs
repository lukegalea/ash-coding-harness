defmodule Harness.Drive.DataTest do
  @moduledoc """
  A task's staged data: its digest, the shell check that recomputes it at judging time, and
  staging a copy read-only into a checkout. Refusals first: missing, empty, unreadable or
  changed data never reads as the data the task named.
  """
  use ExUnit.Case, async: true

  alias Harness.Drive.Data

  setup do
    dir = Harness.TestTmp.dir("drive-data")

    on_exit(fn ->
      System.cmd("chmod", ["-R", "u+w", dir], stderr_to_stdout: true)
      File.rm_rf!(dir)
    end)

    src = Path.join(dir, "src")
    File.mkdir_p!(Path.join(src, "events/2019"))
    File.write!(Path.join(src, "items.csv"), "id,qty\n1,2\n")
    File.write!(Path.join(src, "events/2019/part one.csv"), "case,activity\nA,create\n")
    File.write!(Path.join(src, "events/b.csv"), "")
    %{dir: dir, src: src}
  end

  defp check(root, path, digest) do
    {out, code} =
      System.cmd("/bin/sh", ["-c", Data.check_command(path, digest)],
        cd: root,
        stderr_to_stdout: true
      )

    {code, out}
  end

  describe "digest/1 refuses" do
    test "a missing directory, a file, and an empty directory", %{dir: dir} do
      assert {:error, msg} = Data.digest(Path.join(dir, "nope"))
      assert msg =~ "no data directory"

      File.write!(Path.join(dir, "f"), "x")
      assert {:error, msg} = Data.digest(Path.join(dir, "f"))
      assert msg =~ "not a directory"

      File.mkdir_p!(Path.join(dir, "empty/sub"))
      assert {:error, msg} = Data.digest(Path.join(dir, "empty"))
      assert msg =~ "no files"
    end

    test "a symbolic link, inside or pointing out", %{src: src} do
      File.ln_s!("/etc/hostname", Path.join(src, "events/link"))
      assert {:error, msg} = Data.digest(src)
      assert msg =~ "events/link"
      assert msg =~ "not a regular file"
    end

    test "a file name with a newline or a backslash", %{src: src} do
      File.write!(Path.join(src, "a\nb.csv"), "x")
      assert {:error, msg} = Data.digest(src)
      assert msg =~ "file name"
    end
  end

  describe "digest/1 and the check command" do
    test "agree, and the check fails on a changed, added or removed file", %{dir: dir, src: src} do
      assert {:ok, "sha256:" <> hex = digest} = Data.digest(src)
      assert hex =~ ~r/\A[0-9a-f]{64}\z/
      assert {0, _} = check(dir, "src", digest)

      File.write!(Path.join(src, "items.csv"), "id,qty\n1,3\n")
      assert {:ok, changed} = Data.digest(src)
      refute changed == digest
      assert {code, _} = check(dir, "src", digest)
      refute code == 0
      assert {0, _} = check(dir, "src", changed)

      File.write!(Path.join(src, "extra.csv"), "")
      assert {code, _} = check(dir, "src", changed)
      refute code == 0
      File.rm!(Path.join(src, "extra.csv"))

      File.rm!(Path.join(src, "events/b.csv"))
      assert {code, _} = check(dir, "src", changed)
      refute code == 0
    end

    test "the check fails on a symbolic link and on a missing directory", %{dir: dir, src: src} do
      {:ok, digest} = Data.digest(src)
      File.ln_s!("items.csv", Path.join(src, "alias.csv"))
      assert {code, _} = check(dir, "src", digest)
      refute code == 0

      assert {code, _} = check(dir, "nope", digest)
      refute code == 0
    end

    test "the digest is the sha256 of a sha256sum listing a person can recompute", %{src: src} do
      {listing, 0} =
        System.cmd(
          "/bin/sh",
          ["-c", "find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum"],
          cd: src
        )

      assert {:ok, "sha256:" <> hex} = Data.digest(src)
      assert hex == Base.encode16(:crypto.hash(:sha256, listing), case: :lower)
    end
  end

  describe "stage/3" do
    test "copies the data in read-only and returns its digest", %{dir: dir, src: src} do
      {:ok, digest} = Data.digest(src)
      checkout = Path.join(dir, "checkout")
      File.mkdir_p!(checkout)

      assert {:ok, ^digest} = Data.stage(src, checkout, "data/dev")
      dest = Path.join(checkout, "data/dev")
      assert File.read!(Path.join(dest, "items.csv")) == "id,qty\n1,2\n"

      for path <- [dest, Path.join(dest, "items.csv"), Path.join(dest, "events/2019")] do
        assert Bitwise.band(File.stat!(path).mode, 0o222) == 0, path
      end

      # Root ignores file modes, so the write probe only holds for a non-root worker.
      uid = System.cmd("id", ["-u"]) |> elem(0) |> String.trim()

      if uid != "0" do
        assert {:error, _} = File.write(Path.join(dest, "items.csv"), "changed")
      end
    end

    test "refuses a missing source and a destination that exists", %{dir: dir, src: src} do
      checkout = Path.join(dir, "checkout")
      File.mkdir_p!(Path.join(checkout, "data"))

      assert {:error, msg} = Data.stage(Path.join(dir, "nope"), checkout, "fresh")
      assert msg =~ "no data directory"
      refute File.exists?(Path.join(checkout, "fresh"))

      assert {:error, msg} = Data.stage(src, checkout, "data")
      assert msg =~ "already exists"
    end

    test "refuses a source with a link and leaves nothing staged", %{dir: dir, src: src} do
      File.ln_s!("items.csv", Path.join(src, "alias.csv"))
      checkout = Path.join(dir, "checkout")
      File.mkdir_p!(checkout)

      assert {:error, msg} = Data.stage(src, checkout, "data")
      assert msg =~ "not a regular file"
      refute File.exists?(Path.join(checkout, "data"))
    end
  end

  describe "writable!/1" do
    test "gives write permission back, so a checkout holding staged data can be removed", %{
      dir: dir,
      src: src
    } do
      checkout = Path.join(dir, "checkout")
      File.mkdir_p!(checkout)
      {:ok, _} = Data.stage(src, checkout, "data")
      Data.writable!(checkout)
      assert {:ok, _} = File.rm_rf(checkout)
      refute File.exists?(checkout)
    end
  end
end
