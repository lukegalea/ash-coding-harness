defmodule Harness.Drive.FormattingTest do
  use ExUnit.Case, async: false

  alias Harness.Drive.Formatting

  defp git!(dir, args) do
    {out, 0} =
      System.cmd(
        "git",
        ["-C", dir, "-c", "user.name=t", "-c", "user.email=t@example.com" | args],
        stderr_to_stdout: true
      )

    String.trim(out)
  end

  defp project!(name, files) do
    dir = Harness.TestTmp.dir("formatting-#{name}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    File.write!(Path.join(dir, "mix.exs"), """
    defmodule FormattingProbe.MixProject do
      use Mix.Project
      def project, do: [app: :formatting_probe, version: "0.1.0", deps: []]
    end
    """)

    File.write!(Path.join(dir, ".formatter.exs"), "[inputs: [\"lib/**/*.{ex,exs}\"]]\n")

    for {rel, text} <- files do
      path = Path.join(dir, rel)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, text)
    end

    git!(dir, ["init", "-q"])
    git!(dir, ["add", "."])
    git!(dir, ["commit", "-qm", "base"])
    {dir, git!(dir, ["rev-parse", "HEAD"])}
  end

  defp closed(fun) do
    if Harness.Execution.ClosedChildView.available?(), do: fun.(), else: :ok
  end

  test "lists unformatted files and reports formatted once they are formatted" do
    closed(fn ->
      {dir, base} =
        project!("formatted", %{"lib/probe.ex" => "defmodule Probe do\n  def x, do: :ok\nend\n"})

      File.write!(Path.join(dir, "lib/probe.ex"), "defmodule Probe do\n  def x, do:  :ok\nend\n")

      assert %{result: "not_formatted", unformatted: ["lib/probe.ex"]} =
               Formatting.check(%{path: dir, base: base}, closed_view: true)

      File.write!(
        Path.join(dir, "lib/probe.ex"),
        "defmodule Probe do\n  def x, do: :ok\n  def y, do: :ok\nend\n"
      )

      assert %{result: "formatted", unformatted: []} =
               Formatting.check(%{path: dir, base: base}, closed_view: true)
    end)
  end

  test "a file outside a Mix project is not known" do
    dir = Harness.TestTmp.dir("formatting-nomix")
    File.mkdir_p!(Path.join(dir, "lib"))
    on_exit(fn -> File.rm_rf!(dir) end)
    File.write!(Path.join(dir, "lib/plain.ex"), "defmodule Plain do\nend\n")
    git!(dir, ["init", "-q"])
    git!(dir, ["add", "."])
    git!(dir, ["commit", "-qm", "base"])
    base = git!(dir, ["rev-parse", "HEAD"])
    File.write!(Path.join(dir, "lib/plain.ex"), "defmodule Plain do\n  def x, do: 1\nend\n")

    assert %{result: "not_known", unformatted: []} =
             Formatting.check(%{path: dir, base: base}, closed_view: true)
  end

  test "the open view records not_known, never formatted" do
    {dir, base} =
      project!("open", %{"lib/probe.ex" => "defmodule Probe do\n  def x, do: :ok\nend\n"})

    File.write!(Path.join(dir, "lib/probe.ex"), "defmodule Probe do\n  def x, do:  :ok\nend\n")

    assert %{result: "not_known", unformatted: []} =
             Formatting.check(%{path: dir, base: base}, closed_view: false)
  end

  test "a formatter that cannot run is not known" do
    closed(fn ->
      {dir, base} =
        project!("broken-formatter", %{
          "lib/probe.ex" => "defmodule Probe do\n  def x, do: :ok\nend\n"
        })

      File.write!(Path.join(dir, ".formatter.exs"), "raise \"formatter cannot load\"\n")
      File.write!(Path.join(dir, "lib/probe.ex"), "defmodule Probe do\n  def x, do:  :ok\nend\n")

      assert %{result: "not_known"} =
               Formatting.check(%{path: dir, base: base}, closed_view: true)
    end)
  end

  test "a file whose name looks like an option is checked as a file" do
    closed(fn ->
      {dir, base} =
        project!("option-name", %{
          "lib/--check-formatted.exs" => "defmodule OptionName do\n  def x, do: :ok\nend\n"
        })

      File.write!(
        Path.join(dir, "lib/--check-formatted.exs"),
        "defmodule OptionName do\n  def x, do:  :ok\nend\n"
      )

      assert %{result: "not_formatted", unformatted: ["lib/--check-formatted.exs"]} =
               Formatting.check(%{path: dir, base: base}, closed_view: true)
    end)
  end

  test "a format check that fails half way is not known" do
    closed(fn ->
      {dir, base} =
        project!("half-way", %{
          "lib/good.ex" => "defmodule Good do\n  def x, do: :ok\nend\n",
          "lib/bad.ex" => "defmodule Bad do\n  def x, do: :ok\nend\n"
        })

      File.write!(Path.join(dir, "lib/good.ex"), "defmodule Good do\n  def x, do:  :ok\nend\n")
      File.write!(Path.join(dir, "lib/bad.ex"), "defmodule Bad do\n  def x( do\nend\n")

      assert %{result: "not_known"} =
               Formatting.check(%{path: dir, base: base}, closed_view: true)
    end)
  end

  test "formatted success passes under the closed view" do
    closed(fn ->
      {dir, base} =
        project!("closed-pass", %{"lib/probe.ex" => "defmodule Probe do\n  def x, do: :ok\nend\n"})

      File.write!(
        Path.join(dir, "lib/probe.ex"),
        "defmodule Probe do\n  def x, do: :ok\n  def y, do: :ok\nend\n"
      )

      assert %{result: "formatted", unformatted: []} =
               Formatting.check(%{path: dir, base: base}, closed_view: true)
    end)
  end
end
