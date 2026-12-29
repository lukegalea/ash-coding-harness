defmodule Harness.WorkTest do
  @moduledoc """
  The work-item core (#174): one canonical item across source systems, the
  survivorship rule as data, the echo, and the agent's four verbs. Every
  landing goes through the real resources and `AshMdm.Assertions.fold/3`.
  """
  use ExUnit.Case, async: false

  require Ash.Query

  alias Harness.Repo
  alias Harness.Work
  alias Harness.Work.{Assertion, Fold, Item, Land, Outbound, Ref, States}

  @t0 ~U[2026-12-01 10:00:00.000000Z]
  @t1 ~U[2026-12-02 10:00:00.000000Z]
  @t2 ~U[2026-12-03 10:00:00.000000Z]

  setup do
    {:ok, _} = Application.ensure_all_started(:harness)
    clean()
    on_exit(fn -> clean() end)
    :ok
  end

  defp clean do
    for table <- ~w(work_assertions work_outbound work_refs work_items) do
      Ecto.Adapters.SQL.query!(Repo, "DELETE FROM #{table}", [])
    end
  end

  defp land(fields) do
    assert {:ok, landed} = Land.land(fields)
    landed
  end

  defp plane(fields) do
    Keyword.merge([system: "plane", project: "ENG", external_id: "7"], fields)
  end

  defp linear(fields) do
    Keyword.merge([system: "linear", project: "ENG", external_id: "LIN-5"], fields)
  end

  defp statements(item_id) do
    Assertion
    |> Ash.Query.filter(golden_id == ^item_id)
    |> Ash.read!(authorize?: false)
  end

  defp get(%Item{} = item), do: Ash.get!(Item, item.id, domain: Harness.Domain, authorize?: false)

  defp open_item(title) do
    {:ok, l} =
      Land.land(
        system: "plane",
        project: "ENG",
        external_id: title,
        version: "v1",
        observed_at: @t0,
        attributes: %{"title" => title, "state" => "open"}
      )

    l.item
  end

  describe "one thing, one item" do
    test "a first landing opens an item and names it in its system" do
      l =
        land(
          plane(
            version: "v1",
            observed_at: @t0,
            external_key: "ENG-7",
            attributes: %{
              "title" => "Ship it",
              "description" => "the thing",
              "state" => "open",
              "kind" => "story"
            }
          )
        )

      assert l.status == :landed
      assert l.opened
      assert %{kind: :story, title: "Ship it", description: "the thing", state: :open} = l.item
      assert l.ref.external_key == "ENG-7"

      assert %Ref{item_id: id, last_version: "v1"} = Ref.locate("plane", "ENG", "7")
      assert id == l.item.id
    end

    test "a landing with no title cannot open an item" do
      assert {:error, {:no_title, {"plane", "ENG", "8"}}} =
               Land.land(
                 plane(
                   external_id: "8",
                   version: "v1",
                   observed_at: @t0,
                   attributes: %{"state" => "open"}
                 )
               )

      assert Work.backlog_next() == []
    end

    test "a nil value says nothing" do
      l =
        land(
          plane(
            version: "v1",
            observed_at: @t0,
            attributes: %{"title" => "T", "description" => nil}
          )
        )

      assert l.asserted == ["title"]
      assert Enum.map(statements(l.item.id), & &1.attribute) == ["title"]
    end

    test "an unknown kind is refused before anything is written" do
      assert {:error, {:invalid, {:kind, "emergency"}}} =
               Land.land(
                 plane(
                   version: "v1",
                   observed_at: @t0,
                   attributes: %{"title" => "T", "kind" => "emergency"}
                 )
               )

      assert Work.backlog_next() == []
    end
  end

  describe "who wins" do
    test "two systems, one item: the second is linked and both speak" do
      l = land(plane(version: "v1", observed_at: @t0, attributes: %{"title" => "Ship it"}))

      assert {:ok, _} = Work.link(l.item, "linear", "ENG", "LIN-5", external_key: "ENG-5")

      later =
        land(
          linear(
            version: "v1",
            observed_at: @t1,
            attributes: %{"title" => "Ship it (linear)", "state" => "active"}
          )
        )

      refute later.opened
      assert later.item.id == l.item.id
      # Title: the value held stands against a later import.
      assert later.changed == ["state"]
      assert later.item.title == "Ship it"
      assert later.item.state == :active

      view = Fold.view(later.item)
      assert Map.get(view.provenance, "state")["source"] == "linear"
      assert view.provenance["title"]["source"] == "plane"
    end

    test "a person's edit outranks any import, and keeps doing so" do
      l = land(plane(version: "v1", observed_at: @t0, attributes: %{"title" => "Ship it"}))
      {:ok, _} = Work.link(l.item, "linear", "ENG", "LIN-5")

      edited =
        land(
          linear(
            version: "v2",
            observed_at: @t1,
            origin: :human,
            actor: "luke",
            attributes: %{"title" => "Ship it properly"}
          )
        )

      assert edited.item.title == "Ship it properly"
      assert Fold.view(edited.item).provenance["title"]["origin"] == "human"
      assert edited.item.id == l.item.id

      stale =
        land(
          plane(
            version: "v3",
            observed_at: @t2,
            attributes: %{"title" => "Ship it", "description" => "added later"}
          )
        )

      assert stale.item.title == "Ship it properly"
      assert stale.item.description == "added later"
    end

    test "a source corrects only itself" do
      l = land(plane(version: "v1", observed_at: @t0, attributes: %{"title" => "Ship it"}))

      assert land(plane(version: "v2", observed_at: @t1, attributes: %{"title" => "Ship it now"})).item.title ==
               "Ship it now"

      Work.link(l.item, "linear", "ENG", "LIN-5")

      other =
        land(linear(version: "v1", observed_at: @t2, attributes: %{"title" => "Something else"}))

      assert other.item.title == "Ship it now"
    end

    test "the harness owns state: a later import cannot undo a claim" do
      l =
        land(
          plane(version: "v1", observed_at: @t0, attributes: %{"title" => "T", "state" => "open"})
        )

      run = Ash.UUID.generate()
      assert {:ok, claimed} = Work.claim(l.item, run)
      assert claimed.state == :active
      assert claimed.owner == "harness"
      assert claimed.regarding_id == run

      stale =
        land(
          plane(version: "v9", observed_at: @t2, attributes: %{"title" => "T", "state" => "open"})
        )

      assert stale.item.state == :active
      assert Fold.view(stale.item).provenance["state"]["source"] == "harness"

      assert {:ok, done} = Work.update(stale.item, %{"state" => "done"})
      assert done.state == :done
    end

    test "order does not matter" do
      x =
        land(
          plane(version: "v1", observed_at: @t0, external_id: "X", attributes: %{"title" => "A"})
        )

      Work.link(x.item, "linear", "ENG", "Y")

      land(
        linear(version: "v1", observed_at: @t1, external_id: "Y", attributes: %{"title" => "B"})
      )

      y =
        land(
          linear(version: "v1", observed_at: @t1, external_id: "Z", attributes: %{"title" => "B"})
        )

      Work.link(y.item, "plane", "ENG", "W")

      land(
        plane(version: "v1", observed_at: @t0, external_id: "W", attributes: %{"title" => "A"})
      )

      assert Fold.view(get(x.item)).merged == Fold.view(get(y.item)).merged
    end
  end

  describe "the echo" do
    test "the source reporting our own write changes nothing" do
      l =
        land(
          plane(version: "v1", observed_at: @t0, attributes: %{"title" => "T", "state" => "open"})
        )

      {:ok, _} = Work.claim(l.item, nil)
      before = length(statements(l.item.id))

      outbound =
        Ash.create!(
          Outbound,
          %{
            item_id: l.item.id,
            system: "plane",
            project: "ENG",
            external_id: "7",
            operation: "state",
            delivery_key: "d1"
          },
          action: :record,
          domain: Harness.Domain,
          authorize?: false
        )

      # The read-back after the write: the version the source now reports.
      Ash.update!(outbound, %{source_version: "v9"},
        action: :reconcile,
        domain: Harness.Domain,
        authorize?: false
      )

      echo =
        land(
          plane(
            version: "v9",
            observed_at: @t2,
            attributes: %{"title" => "T", "state" => "active"}
          )
        )

      assert echo.status == :echo
      assert length(statements(l.item.id)) == before
      assert echo.ref.last_version == "v9"

      fresh =
        land(
          plane(
            version: "v10",
            observed_at: @t2,
            attributes: %{"title" => "T", "state" => "done"}
          )
        )

      assert fresh.status == :landed
      # Still the harness's state: the import is not an echo and does not win.
      assert fresh.item.state == :active
    end

    test "the same landing twice is one statement" do
      fields =
        plane(version: "v1", observed_at: @t0, attributes: %{"title" => "T", "state" => "open"})

      l = land(fields)
      assert length(statements(l.item.id)) == 2

      again = land(fields)
      assert again.changed == []
      assert length(statements(l.item.id)) == 2
    end

    test "an adapter can name its own write as an echo" do
      l = land(plane(version: "v1", observed_at: @t0, attributes: %{"title" => "T"}))

      echo =
        land(
          plane(version: "v2", observed_at: @t1, echo: true, attributes: %{"title" => "Changed"})
        )

      assert echo.status == :echo
      assert Repo.get!(Item, l.item.id).title == "T"
    end
  end

  describe "the agent's verbs" do
    test "backlog lists open items oldest first; a claim leaves it" do
      a = open_item("first")
      b = open_item("second")
      c = open_item("third")
      {:ok, _} = Work.claim(b, Ash.UUID.generate())

      assert Enum.map(Work.backlog_next(), & &1.id) == [a.id, c.id]
      assert [%{id: id}] = Work.backlog_next(limit: 1)
      assert id == a.id
      assert [%{id: id}] = Work.backlog_next(states: [:active])
      assert id == b.id
      assert Enum.map(Work.backlog_next(kind: :task), & &1.id) == [a.id, c.id]
      assert Work.backlog_next(kind: :story) == []

      assert {:ok, shown} = Work.show(c)
      assert shown.state == :open
      assert [%{system: "plane", external_id: "third"}] = shown.refs
      assert shown.view.merged["title"] == "third"
    end

    test "link refuses to move a thing between items" do
      a = open_item("one")
      b = open_item("two")

      assert {:error, {:conflict, other}} = Work.link(b, "plane", "ENG", "one")
      assert other == a.id

      # Already this item's: fine, and no second reference.
      assert {:ok, _} = Work.link(a, "plane", "ENG", "one")
      assert length(Ref |> Ash.Query.filter(item_id == ^a.id) |> Ash.read!()) == 1
      assert {:ok, _} = Work.link(a, "jira", "OPS", "OPS-1", external_key: "OPS-1", url: "u")
    end

    test "update refuses an attribute name that is not a string" do
      a = open_item("one")
      assert {:error, {:invalid, {:attribute, :priority}}} = Work.update(a, %{priority: "high"})
      assert {:ok, _} = Work.update(a, %{state: "blocked"})
      assert Repo.get!(Item, a.id).state == :blocked
    end
  end

  describe "the decode table" do
    test "maps many statuses to few states, with a declared default" do
      table = %{"In Progress" => :active, "In Review" => :review, :default => :open}

      assert States.decode("In Progress", table) == :active
      assert States.decode("Peer review", table) == :open
      assert States.validate_table(table) == :ok
    end

    test "refuses a table without a canonical default or with a non-canonical state" do
      assert {:error, ["no default declared"]} = States.validate_table(%{"x" => :open})
      assert {:error, [_]} = States.validate_table(%{"x" => :flying, :default => :open})
      assert {:error, [_]} = States.validate_table(%{"x" => :open, :default => :flying})

      assert_raise ArgumentError, ~r/invalid decode table/, fn ->
        States.decode("x", %{"x" => :open})
      end
    end
  end

  describe "the gate" do
    test "assertions are read only through an item that exists" do
      l = land(plane(version: "v1", observed_at: @t0, attributes: %{"title" => "T"}))

      rows =
        Assertion
        |> Ash.Query.new()
        |> Ash.Query.set_argument(:item_id, l.item.id)
        |> Ash.Query.for_read(:for_item)
        |> Ash.read!()

      assert length(rows) == 1

      assert {:error, error} =
               Assertion
               |> Ash.Query.new()
               |> Ash.Query.set_argument(:item_id, Ash.UUID.generate())
               |> Ash.Query.for_read(:for_item)
               |> Ash.read()

      assert Exception.message(error) =~ ~r/not found/i
    end
  end
end
