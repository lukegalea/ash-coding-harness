Code.require_file("../support/properties.exs", __DIR__)

defmodule Harness.ToolCall.CastProperties do
  @moduledoc """
  The model's `apply_edit` arguments pass through Ash's argument cast before the router sees them. Ash's
  string cast turns `""` into `nil` (`allow_empty?` defaults to false) and trims, so `new_text: ""`, the
  documented way to delete, reached the router as a missing field, so a deletion
  could never work. `apply_edit_cast_test.exs` pins `""`, `" \\n"` and a
  missing field; these say it for every string the model can send, through the router and the kit.

  The oracle is what the router assumes (`Harness.Edit.Route`): `new_text` is *present* whenever the model sent
  a string, and only a missing or null one is missing; an empty or whitespace-only one is `""`, which
  deletes `old_text`; anything else arrives trimmed (section 70 records the trimming, left in place on
  purpose).
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Harness.Edit.Route
  alias Harness.Execution.Executor.InVm

  defp plan(label, gate_runs), do: Harness.Properties.plan("Cast: " <> label, gate_runs)

  # The cast, then what `Harness.ToolCall.Actions` hands the executor: string keys, nils dropped.
  defp cast(action, args) do
    Harness.ToolCall
    |> Ash.ActionInput.for_action(action, Map.new(args))
    |> Map.fetch!(:arguments)
    |> Map.new(fn {key, value} -> {to_string(key), value} end)
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  @edges [
    "",
    " ",
    "\n",
    "\t \n",
    "\u00A0",
    "\u2003x\u2003",
    " x ",
    "x\n",
    "\n\nx\n\n",
    "\r\n",
    "\u0000",
    "é",
    "└─",
    "😀",
    "\"",
    "\\",
    "{}",
    "#"
  ]

  # strings of every kind the model sends: empty, whitespace of every width, text, multi-byte, and the
  # two glued together
  defp text do
    gen all parts <-
              StreamData.list_of(
                StreamData.one_of([
                  StreamData.member_of(@edges),
                  StreamData.string(:printable, max_length: 12),
                  StreamData.string([?\s, ?\t, ?\n], max_length: 4)
                ]),
                max_length: 6
              ) do
      Enum.join(parts)
    end
  end

  property "any string new_text survives the cast: never nil, whitespace-only is the empty string" do
    {seed, runs} = plan("new_text survives", 500)

    check all new_text <- text(), initial_seed: seed, max_runs: runs do
      args = cast(:kit_apply_edit, path: "a.ex", old_text: "dead()", new_text: new_text)

      assert %{"new_text" => cast_text} = args

      assert is_binary(cast_text),
             "a string new_text must not be cast away (got #{inspect(cast_text)})"

      assert cast_text == String.trim(new_text)
      assert cast_text == "" == (String.trim(new_text) == "")
    end
  end

  property "a missing or null new_text stays missing, whatever else the call carries" do
    {seed, runs} = plan("missing stays missing", 250)

    check all old_text <- StreamData.string(:alphanumeric, min_length: 1, max_length: 12),
              null? <- StreamData.boolean(),
              initial_seed: seed,
              max_runs: runs do
      base = [path: "a.ex", old_text: old_text]
      args = cast(:kit_apply_edit, if(null?, do: [new_text: nil] ++ base, else: base))

      refute Map.has_key?(args, "new_text")
      assert {:error, message} = Route.pick(args)
      assert message =~ "new_text"
    end
  end

  property "whatever new_text the model sent, the router takes it as the replacement of old_text" do
    {seed, runs} = plan("router sees the replacement", 500)

    check all old_text <- StreamData.string(:alphanumeric, min_length: 1, max_length: 12),
              new_text <- text(),
              initial_seed: seed,
              max_runs: runs do
      args =
        cast(:kit_apply_edit,
          path: "a.ex",
          old_text: old_text,
          new_text: new_text,
          digest: "sha256:x"
        )

      assert {:ok, :text, "edit", tool_args, []} = Route.pick(args)
      assert tool_args["old_text"] == old_text
      assert tool_args["new_text"] == String.trim(new_text)
    end
  end

  describe "through the kit" do
    setup do
      root = Harness.TestTmp.setup_dir("cast-props")
      %{root: root}
    end

    property "the edit is applied with exactly the replacement the cast leaves: an empty one deletes",
             %{
               root: root
             } do
      {seed, runs} = plan("end to end", 150)
      file = Path.join(root, "f.txt")

      check all old_text <- StreamData.string(:alphanumeric, min_length: 4, max_length: 12),
                new_text <- text(),
                initial_seed: seed,
                max_runs: runs do
        before = "<#{old_text}>\n"
        File.write!(file, before)
        expected = String.trim(new_text)

        args =
          cast(:kit_apply_edit,
            path: "f.txt",
            old_text: old_text,
            new_text: new_text,
            digest: AshAgentTools.Kit.digest(before)
          )

        if expected == old_text do
          # the kit refuses an edit that changes nothing
          assert {:error, _} = InVm.execute(root, "apply_edit", args)
        else
          assert {:ok, _} = InVm.execute(root, "apply_edit", args)
          assert File.read!(file) == "<#{expected}>\n"
        end
      end
    end
  end
end
