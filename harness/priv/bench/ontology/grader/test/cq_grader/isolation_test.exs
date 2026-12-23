defmodule CqGrader.IsolationTest do
  @moduledoc """
  The grader refuses to grade when code that is not its own is loaded in its VM: a
  module of the app under test compiled from source, or one read from another build,
  whatever it is called.
  """
  use ExUnit.Case, async: false

  import CqGrader.TestData

  alias CqGrader.Isolation

  setup do
    CqGrader.CqLib.load!()
    :ok
  end

  defp unload(module) do
    :code.purge(module)
    :code.delete(module)
    :code.purge(module)
  end

  defp gradable do
    template = template("members-with-overdue-notices")

    key =
      key(%{
        "cq" => template["id"],
        "answer_type" => "count",
        "answer" => 1,
        "evidence" => %{"basis" => "rows", "addresses" => [addr("member", "M1")]},
        "population" => 10
      })

    {template, key,
     run(%{"answer" => 1, "refs" => [addr("member", "M1")], "gap" => nil}, [addr("member", "M1")])}
  end

  test "the grader's own VM, with the CQ set library loaded, is clean" do
    assert Isolation.check() == :ok
    {template, key, run} = gradable()
    assert {:ok, %{"verdict" => "in"}} = CqGrader.grade(template, key, run, slice: slice())
  end

  # Compiling a string also leaves Elixir's evaluation module for it (`nofile`), which is
  # foreign as well; both are unloaded after the test.
  defp loading(fun) do
    before = Isolation.foreign()
    result = fun.()
    loaded = Isolation.foreign() -- before
    on_exit(fn -> Enum.each(loaded, &unload/1) end)
    {result, loaded}
  end

  test "a module of the app under test compiled into the VM stops grading" do
    {_, loaded} =
      loading(fn ->
        Code.compile_string("defmodule Fixture.Library.Loan do\n  def read, do: []\nend\n")
      end)

    assert Fixture.Library.Loan in loaded
    assert {:error, foreign} = Isolation.check()
    assert Fixture.Library.Loan in foreign

    {template, key, run} = gradable()
    assert {:error, {:isolation, ^foreign}} = CqGrader.grade(template, key, run)
  end

  test "a renamed copy read from another build's beam file stops grading too" do
    dir = Path.join(System.tmp_dir!(), "cq-grader-foreign-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    {[{module, beam}], _} =
      loading(fn ->
        Code.compile_string("defmodule RenamedCopy.Loans do\n  def read, do: []\nend\n")
      end)

    unload(module)
    path = Path.join(dir, "#{module}.beam")
    File.write!(path, beam)
    {:module, ^module} = :code.load_abs(String.to_charlist(Path.rootname(path)))
    on_exit(fn -> unload(module) end)

    assert {:error, foreign} = Isolation.check()
    assert RenamedCopy.Loans in foreign
    assert :code.which(RenamedCopy.Loans) == String.to_charlist(path)
  end
end
