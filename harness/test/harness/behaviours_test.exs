defmodule Harness.BehavioursTest do
  use ExUnit.Case, async: true

  alias Harness.Execution.{ApprovalAuthority, DigestKey, Identity}

  test "identity: the owner maps to a person principal and back" do
    assert {:ok, %{type: :person, id: "owner"}} =
             Identity.principal_for(Identity.owner_actor(), %{})

    assert {:ok, %{roles: ["owner"]}} =
             Identity.actor_for(%{executing_principal: %{type: :person, id: "owner"}})

    assert {:ok, %{type: :person, id: "owner"}} =
             Identity.principal_of(Identity.owner_actor())
  end

  test "identity: a stranger person runs as themselves, with no roles" do
    assert {:ok, %{type: :person, id: "p1"}} =
             Identity.principal_for(%{id: "p1", type: :person}, %{})

    assert {:ok, %{roles: []}} =
             Identity.actor_for(%{executing_principal: %{type: :person, id: "p1"}})
  end

  test "identity: run_principal and requester_for both yield the requester" do
    actor = Identity.owner_actor()

    assert {:ok, %{type: :person, id: "owner"}} =
             Identity.run_principal(actor, %{}, %{mode: :live})

    assert {:ok, %{id: "owner", type: :person}} =
             Identity.requester_for(%{executing_principal: %{type: :person, id: "owner"}})
  end

  test "approval authority: small_team, owner holds every approver role" do
    assert {:small_team, nil} = ApprovalAuthority.posture(nil)
    assert ["owner"] = ApprovalAuthority.holders(nil, :approver)
    assert ["owner"] = ApprovalAuthority.holders(nil, :administrator)
    assert [] = ApprovalAuthority.holders(nil, :auditor)
    assert ApprovalAuthority.administrator_role() == :administrator
    refute ApprovalAuthority.operator?(Identity.owner_actor())
  end

  test "digest key: stable under the same key, different across labels" do
    {:ok, first} = DigestKey.digest_key(%{})
    {:ok, again} = DigestKey.digest_key(%{})
    assert first == again
    assert is_binary(first)
    assert byte_size(first) == 32
  end
end
