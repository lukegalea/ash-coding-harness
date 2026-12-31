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

      assert %{result: "not_formatted", unformatted: ["lib/probe.ex"], unchecked: []} =
               Formatting.check(%{path: dir, base: base}, closed_view: true)

      File.write!(
        Path.join(dir, "lib/probe.ex"),
        "defmodule Probe do\n  def x, do: :ok\n  def y, do: :ok\nend\n"
      )

      assert %{result: "formatted", unformatted: [], unchecked: []} =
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

      assert %{result: "formatted", unformatted: [], unchecked: []} =
               Formatting.check(%{path: dir, base: base}, closed_view: true)
    end)
  end

  test "no changed Elixir files is nothing_to_check" do
    {dir, base} = project!("nothing", %{"README.md" => "readme\n"})
    File.write!(Path.join(dir, "README.md"), "changed\n")

    assert %{result: "nothing_to_check", unformatted: [], unchecked: []} =
             Formatting.check(%{path: dir, base: base}, closed_view: true)
  end

  test "a broken project lists its files as unchecked while a good project lists its unformatted files" do
    closed(fn ->
      dir = Harness.TestTmp.dir("formatting-two-projects")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)

      for name <- ["good", "bad"] do
        pdir = Path.join(dir, name)
        File.mkdir_p!(Path.join(pdir, "lib"))

        File.write!(Path.join(pdir, "mix.exs"), """
        defmodule #{String.capitalize(name)}Probe.MixProject do
          use Mix.Project
          def project, do: [app: :#{name}_probe, version: "0.1.0", deps: []]
        end
        """)

        File.write!(
          Path.join(pdir, ".formatter.exs"),
          if(name == "bad",
            do: "raise \"bad formatter\"\n",
            else: "[inputs: [\"lib/**/*.ex\"]]\n"
          )
        )

        File.write!(
          Path.join(pdir, "lib/#{name}.ex"),
          "defmodule Probe#{String.capitalize(name)} do\n  def x, do: :ok\nend\n"
        )
      end

      git!(dir, ["init", "-q"])
      git!(dir, ["add", "."])
      git!(dir, ["commit", "-qm", "base"])
      base = git!(dir, ["rev-parse", "HEAD"])

      File.write!(
        Path.join(dir, "good/lib/good.ex"),
        "defmodule ProbeGood do\n  def x, do:  :ok\nend\n"
      )

      File.write!(
        Path.join(dir, "bad/lib/bad.ex"),
        "defmodule ProbeBad do\n  def x, do:  :ok\nend\n"
      )

      assert %{
               result: "not_known",
               unformatted: ["good/lib/good.ex"],
               unchecked: ["bad/lib/bad.ex"],
               reason: reason
             } = Formatting.check(%{path: dir, base: base}, closed_view: true)

      assert is_binary(reason)
    end)
  end

  test "a hanging formatter times out as not_known" do
    closed(fn ->
      {dir, base} =
        project!("hang", %{"lib/probe.ex" => "defmodule Probe do\n  def x, do: :ok\nend\n"})

      File.write!(
        Path.join(dir, ".formatter.exs"),
        "Process.sleep(60_000)\n[inputs: [\"lib/**/*.ex\"]]\n"
      )

      git!(dir, ["add", ".formatter.exs"])
      git!(dir, ["commit", "-qm", "hanging formatter"])
      base = git!(dir, ["rev-parse", "HEAD"])
      File.write!(Path.join(dir, "lib/probe.ex"), "defmodule Probe do\n  def x, do:  :ok\nend\n")

      assert %{result: "not_known", unchecked: ["lib/probe.ex"], reason: reason} =
               Formatting.check(%{path: dir, base: base}, closed_view: true, timeout_ms: 250)

      assert reason =~ "timed out"
    end)
  end
end
