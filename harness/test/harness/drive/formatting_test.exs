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

  defp mix_project!(dir, file_text) do
    File.mkdir_p!(Path.join(dir, "lib"))

    File.write!(Path.join(dir, "mix.exs"), """
    defmodule FormattingProbe.MixProject do
      use Mix.Project
      def project, do: [app: :formatting_probe, version: "0.1.0", deps: []]
    end
    """)

    File.write!(Path.join(dir, ".formatter.exs"), "[inputs: [\"lib/**/*.ex\"]]\n")
    File.write!(Path.join(dir, "lib/probe.ex"), file_text)
    git!(dir, ["init", "-q"])
    git!(dir, ["add", "."])
    git!(dir, ["commit", "-qm", "base"])
    git!(dir, ["rev-parse", "HEAD"])
  end

  test "lists an unformatted Elixir file and reports formatted once it is formatted" do
    dir = Harness.TestTmp.dir("formatting-check")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    base = mix_project!(dir, "defmodule Probe do\n  def x, do: :ok\nend\n")
    File.write!(Path.join(dir, "lib/probe.ex"), "defmodule Probe do\n  def x, do:  :ok\nend\n")

    assert %{result: "not_formatted", unformatted: ["lib/probe.ex"]} =
             Formatting.check(%{path: dir, base: base}, closed_view: false)

    File.write!(
      Path.join(dir, "lib/probe.ex"),
      "defmodule Probe do\n  def x, do: :ok\n  def y, do: :ok\nend\n"
    )

    assert %{result: "formatted", unformatted: []} =
             Formatting.check(%{path: dir, base: base}, closed_view: false)
  end

  test "a file outside a Mix project is not known, never formatted" do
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
             Formatting.check(%{path: dir, base: base}, closed_view: false)
  end
end
