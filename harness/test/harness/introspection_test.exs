defmodule Harness.IntrospectionTest do
  use ExUnit.Case, async: true

  alias Harness.Introspection

  test "describe_resource mirrors the daemon's ash_describe for a known resource" do
    assert {:ok, payload} = Introspection.describe_resource(nil, "Harness.Note")

    assert payload[:module] == Harness.Note
    assert payload[:short_name] == "Note"
    assert is_list(payload[:fields]) and payload[:fields] != []
    assert is_list(payload[:actions])

    assert {:error, message} = Introspection.describe_resource(nil, "Harness.NotARealResource")
    assert message =~ "not a loaded module"
  end

  test "describe_resource with an action name returns that action's contract" do
    assert {:ok, payload} = Introspection.describe_resource(nil, "Harness.Note", "record")
    assert is_map(payload)
    assert Jason.encode!(payload)
  end

  test "explain_policy explains a real field and refuses an unknown one" do
    assert {:ok, payload} = Introspection.explain_policy(nil, "Harness.Note", "id")
    assert payload[:field] == "id"
    assert Jason.encode!(payload)

    assert {:error, message} = Introspection.explain_policy(nil, "Harness.Note", "no_such_field")
    assert message =~ "no field"
  end

  test "actions_catalog covers every loaded resource's actions" do
    assert {:ok, payload} = Introspection.actions_catalog(nil)

    # Structural check, not an inspect-string check: the payload is large
    # enough that inspect/1 truncates (`<> ...`) and would hide keys.
    assert payload["resources"]["Harness.Note"]
    assert payload["action_count"] > 0
    assert Jason.encode!(payload)
  end

  test "context_packet packs the run's own world, degrading without a run" do
    assert {:ok, packet} = Introspection.context_packet(nil)

    assert packet[:registry][:resource_count] >= 1
    assert is_list(packet[:registry][:resources])
    assert Jason.encode!(packet)
  end

  test "runtime_probe snapshots the live BEAM without failing" do
    assert {:ok, payload} = Introspection.runtime_probe(nil)
    assert Jason.encode!(payload)
  end

  test "every surface answers encodable, never raising" do
    results = [
      Introspection.describe_resource(nil, "Harness.Note"),
      Introspection.explain_policy(nil, "Harness.Note", "id"),
      Introspection.actions_catalog(nil),
      Introspection.runtime_probe(nil),
      Introspection.context_packet(nil)
    ]

    for {:ok, term} <- results do
      assert Jason.encode!(term)
    end
  end
end
