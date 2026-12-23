defmodule CqGrader.TemplateTest do
  @moduledoc """
  The CQ template schema (`../cq/cq.schema.json`) as the grader reads it: every shipped
  template validates and is locked, `min_evidence.types` replaced `streams` with no
  alias, and `over_cite` is two positive integers or absent.
  """
  use ExUnit.Case, async: true

  import CqGrader.TestData

  alias CqGrader.CqLib

  @roots [Path.expand("../../../cq/smoke", __DIR__)]

  defp shipped do
    for root <- @roots,
        path <- Path.wildcard(Path.join(root, "*.jsonl")),
        line <- File.stream!(path),
        String.trim(line) != "",
        do: {path, Jason.decode!(line)}
  end

  defp with_min(template, fun), do: Map.update!(template, "min_evidence", fun)

  test "the schema validates every shipped template, and each root's lock is current" do
    assert [_ | _] = shipped()

    for {path, template} <- shipped() do
      assert CqLib.template_problems(template) == [], "#{path}: #{template["id"]}"
    end

    for root <- @roots do
      assert {:ok, loaded} = CqLib.load_root(root)
      assert :ok = CqLib.lock_current(loaded)
    end
  end

  test "every shipped template that cites evidence names the address types that count" do
    for {_path, %{"min_evidence" => min} = template} <- shipped(), min["basis"] != "none" do
      assert [_ | _] = min["types"], template["id"]
      refute Map.has_key?(min, "streams"), template["id"]
    end
  end

  test "streams is refused: types replaced it, with no alias" do
    template = template("open-notices-as-of")

    assert [_ | _] =
             CqLib.template_problems(
               with_min(template, &(&1 |> Map.delete("types") |> Map.put("streams", ["notices"])))
             )

    assert [_ | _] =
             CqLib.template_problems(with_min(template, &Map.put(&1, "streams", ["notices"])))
  end

  test "types are address types: lowercase tokens, not the reserved source, one or more" do
    template = template("open-notices-as-of")

    for types <- [["Notice"], ["notice-kind"], ["source"], [""], [], ["notice", "notice"]] do
      assert [_ | _] = CqLib.template_problems(with_min(template, &Map.put(&1, "types", types))),
             inspect(types)
    end

    assert [] =
             CqLib.template_problems(
               with_min(template, &Map.put(&1, "types", ["notice", "loan"]))
             )
  end

  test "over_cite is two positive integers, both required, or absent for no cap" do
    template = template("open-notices-as-of")
    with_cap = &with_min(template, fn min -> Map.put(min, "over_cite", &1) end)

    assert [] = CqLib.template_problems(template)
    refute Map.has_key?(template["min_evidence"], "over_cite")
    assert [] = CqLib.template_problems(with_cap.(%{"factor" => 3, "floor" => 3}))
    assert [] = CqLib.template_problems(with_cap.(%{"factor" => 1, "floor" => 1}))

    for over_cite <- [
          # A factor of 0 gives a cap of max(floor, 0): below a support larger than floor.
          %{"factor" => 0, "floor" => 2},
          %{"factor" => 3, "floor" => 0},
          %{"factor" => -1, "floor" => 3},
          %{"factor" => 1.5, "floor" => 3},
          %{"factor" => "3", "floor" => 3},
          %{"factor" => 3},
          %{"floor" => 3},
          %{"factor" => 3, "floor" => 3, "ceiling" => 9},
          nil,
          3
        ] do
      assert [_ | _] = CqLib.template_problems(with_cap.(over_cite)), inspect(over_cite)
    end
  end
end
