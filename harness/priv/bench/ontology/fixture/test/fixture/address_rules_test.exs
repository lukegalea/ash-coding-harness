defmodule Fixture.AddressRulesTest do
  @moduledoc """
  The id rules of `Fixture.Ask.Address`: the contract's fixed id forms for a host whose
  source keys are not the landing key. Sets the application environment, so not async.
  """
  use ExUnit.Case, async: false

  alias Fixture.Ask.Address

  @base "https://p2p.invalid/slice-1"

  setup do
    previous = Application.fetch_env!(:fixture, :address)

    Application.put_env(:fixture, :address,
      authority: "p2p.invalid",
      types: %{"items" => "item", "rules" => "rule", "events" => "event"},
      parts: ["stream"],
      ids: %{}
    )

    on_exit(fn -> Application.put_env(:fixture, :address, previous) end)
  end

  defp configure(parts, ids) do
    config = Application.fetch_env!(:fixture, :address)
    Application.put_env(:fixture, :address, Keyword.merge(config, parts: parts, ids: ids))
  end

  test "an item's id is <document>_<item>" do
    configure(["stream", "document", "item"], %{"item" => {:join, ["document", "item"], "_"}})

    assert {:ok, text} = Address.of_key("stream=items;document=PO1;item=10", @base)
    assert text == "#{@base}/item/PO1_10"
  end

  test "a rule's id is <rule_id>@<version>, the @ percent-encoded so the id has one reading" do
    configure(["stream", "rule_id", "version"], %{"rule" => {:join, ["rule_id", "version"], "@"}})

    assert {:ok, text} = Address.of_key("stream=rules;rule_id=R7;version=3", @base)
    assert text == "#{@base}/rule/R7%403"
    assert {:ok, %{id: "R7@3"}} = AshProvenance.Address.parse(text, base: @base)
  end

  test "a type with no rule keeps the composite id" do
    configure(["stream", "event_id"], %{})

    assert {:ok, text} = Address.of_key("stream=events;event_id=E9", @base)
    assert text == "#{@base}/event/event_id=E9;stream=events"
  end

  test "a key missing a pair its rule names has no address" do
    configure(["stream", "document"], %{"item" => {:join, ["document", "item"], "_"}})

    assert {:error, message} = Address.of_key("stream=items;document=PO1", @base)
    assert message =~ "document_item"
  end

  test "a key that does not have the host's parts, in order, is not a source key" do
    configure(["stream", "document", "item"], %{})

    refute Address.source_key?("stream=items;item=10;document=PO1")
    refute Address.source_key?("stream=items;document=;item=10")
    assert Address.source_key?("stream=items;document=PO1;item=10")
  end

  test "rewrite writes each key in an answer with the host's rule" do
    configure(["stream", "document", "item"], %{"item" => {:join, ["document", "item"], "_"}})

    assert Address.rewrite(
             %{"items" => ["stream=items;document=PO1;item=10", "plain text"]},
             @base
           ) ==
             %{"items" => ["#{@base}/item/PO1_10", "plain text"]}
  end
end
