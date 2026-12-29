defmodule Harness.Work.AdapterTest do
  @moduledoc """
  The first two source systems' adapters and the intake (#174): what one
  notification from each says, who spoke, the echo, the signature, and the
  route. Every landing goes through `Harness.Work.Land` and the real fold.

  The two Plane fixtures are verbatim from Plane's webhook documentation,
  including the enum-form event name and the `"None"` it writes for a null.
  The Linear fixture follows Linear's documented webhook envelope and Issue
  fields.
  """
  use ExUnit.Case, async: false

  import Plug.Test, only: [conn: 3]

  alias Harness.Repo
  alias Harness.Work.{Intake, Land}
  alias Harness.Work.Adapter.{Linear, Plane}

  @secret "a-webhook-secret-for-tests"
  @plane_var "HARNESS_TEST_PLANE_WEBHOOK_SECRET"
  @linear_var "HARNESS_TEST_LINEAR_WEBHOOK_SECRET"

  # The state and project the Plane fixture names.
  @state_started "067b88e5-304b-4221-ba09-94340dcc36e5"
  @project "59e3be42-87ec-4950-99a3-ae639cf2b089"

  @plane_config %{
    state_groups: %{@state_started => "started"},
    state_names: %{@state_started => "In Progress"},
    overrides: %{},
    self_user_id: "harness-bot"
  }

  @linear_config %{overrides: %{}, self_actor_id: "harness-bot"}

  setup do
    {:ok, _} = Application.ensure_all_started(:harness)
    clean()
    System.put_env([{@plane_var, @secret}, {@linear_var, @secret}])

    on_exit(fn ->
      System.delete_env(@plane_var)
      System.delete_env(@linear_var)
      clean()
    end)

    :ok
  end

  defp clean do
    for table <- ~w(work_assertions work_outbound work_refs work_items) do
      Ecto.Adapters.SQL.query!(Repo, "DELETE FROM #{table}", [])
    end
  end

  @plane_updated Path.join([__DIR__, "..", "..", "fixtures", "plane_workitem_updated.json"])
  @plane_comment Path.join([__DIR__, "..", "..", "fixtures", "plane_workitem_comment.json"])
  @linear_update Path.join([__DIR__, "..", "..", "fixtures", "linear_issue_update.json"])

  defp fixture(path), do: File.read!(path)

  defp parse(path), do: path |> fixture() |> Jason.decode!()

  defp sign(raw, header),
    do: %{header => Base.encode16(:crypto.mac(:hmac, :sha256, @secret, raw), case: :lower)}

  defp put(payload, path, value), do: put_in(payload, path, value)

  defp encode(payload), do: Jason.encode!(payload)

  defp land(fields) do
    assert {:ok, landed} = Land.land(fields)
    landed
  end

  describe "Plane: one work item notification" do
    test "it lands as statements about one item" do
      raw = fixture(@plane_updated)
      assert :ok = Plane.verify(raw, sign(raw, Plane.signature_header()), @secret)

      {:ok, fields} = Plane.decode(parse(@plane_updated), @plane_config)

      assert {:system, "plane"} in fields
      assert {:project, @project} in fields
      assert {:external_id, "775c5716-5302-4617-bb9f-2cd843911268"} in fields
      # `updated_by_id` is "None": Plane itself, or an automation there.
      assert {:origin, :import} in fields
      assert {:echo, false} in fields
      assert %{"state" => "active", "title" => "webhook test 3"} = fields[:attributes]

      landed = land(fields)
      assert landed.opened
      assert %{title: "webhook test 3", state: :active} = landed.item
    end

    test "a null written as the string None reads as absent, not as a value" do
      {:ok, fields} = Plane.decode(parse(@plane_updated), @plane_config)

      # `identifier` is absent from the webhook and `parent_id` is "None".
      assert {:external_key, nil} in fields
      refute Map.has_key?(fields[:attributes], "description")
    end

    test "the event is read in both forms it arrives" do
      dotted = put(parse(@plane_updated), ["event"], "workitem.updated")
      assert {:ok, _} = Plane.decode(dotted, @plane_config)

      enum_form = parse(@plane_updated)
      assert enum_form["event"] == "WebhookScope.ScopeChoices.WORK_ITEM_UPDATED"
      assert {:ok, _} = Plane.decode(enum_form, @plane_config)
    end

    test "a comment is about something attached to the item, and is not landed" do
      payload = parse(@plane_comment)

      assert {:ignore, {:event, "workitem.comment.created"}} =
               Plane.decode(payload, @plane_config)
    end

    test "a deleted item carries no data and is ignored" do
      deleted =
        put(parse(@plane_updated), ["event"], "workitem.deleted")
        |> put(["data"], %{})

      assert {:ignore, :deleted} = Plane.decode(deleted, @plane_config)
    end

    test "a state the config does not name says nothing" do
      config = %{@plane_config | state_groups: %{}, state_names: %{}}
      {:ok, fields} = Plane.decode(parse(@plane_updated), config)
      refute Map.has_key?(fields[:attributes], "state")
    end

    test "a review column decodes by its name, over the group" do
      config = %{
        @plane_config
        | state_names: %{@state_started => "In Review"},
          overrides: %{"In Review" => :review}
      }

      {:ok, fields} = Plane.decode(parse(@plane_updated), config)
      assert fields[:attributes]["state"] == "review"
    end

    test "the harness's own account is the echo of its own write" do
      payload =
        put(parse(@plane_updated), ["data", "updated_by_id"], "harness-bot")

      {:ok, fields} = Plane.decode(payload, @plane_config)

      assert {:echo, true} in fields
      assert {:origin, :import} in fields

      assert {:ok, %{status: :echo}} = Land.land(fields)
      assert [] = Harness.Work.backlog_next()
    end

    test "a person's edit is a human statement, with who in the actor" do
      payload = put(parse(@plane_updated), ["data", "updated_by_id"], "a-person")
      {:ok, fields} = Plane.decode(payload, @plane_config)

      assert {:origin, :human} in fields
      assert {:actor, "a-person"} in fields
      assert {:echo, false} in fields
    end

    test "a body that is not signed with the secret fails" do
      raw = fixture(@plane_updated)
      assert {:error, :bad_signature} = Plane.verify(raw, %{"x-plane-signature" => "00"}, @secret)
      assert {:error, :bad_signature} = Plane.verify(raw, %{}, @secret)

      assert {:error, :bad_signature} =
               Plane.verify(raw, sign(raw, "x-plane-signature"), "another")
    end
  end

  describe "Linear: one issue notification" do
    test "it lands as statements about one item" do
      raw = fixture(@linear_update)
      assert :ok = Linear.verify(raw, sign(raw, Linear.signature_header()), @secret)

      {:ok, fields} = Linear.decode(parse(@linear_update), @linear_config)

      assert {:system, "linear"} in fields
      assert {:project, "ENG"} in fields
      assert {:external_id, "539068e2-ae88-4d09-bd75-22eb4a59612f"} in fields
      assert {:external_key, "ENG-1778"} in fields
      assert {:origin, :human} in fields
      assert {:actor, "b5ea5f1f-8adc-4f52-b4bd-ab4e84cf51ba"} in fields
      assert %{"state" => "active", "title" => "Foo bar"} = fields[:attributes]

      # When the change happened, not when it was read.
      assert {:observed_at, ~U[2020-01-24 09:10:11.084Z]} in fields

      landed = land(fields)
      assert landed.opened
      assert %{title: "Foo bar", state: :active} = landed.item
    end

    test "the workflow types decode, and a type the table lacks says nothing" do
      for {type, expected} <- [
            {"backlog", "open"},
            {"unstarted", "open"},
            {"started", "active"},
            {"completed", "done"},
            {"canceled", "cancelled"}
          ] do
        payload = put(parse(@linear_update), ["data", "state", "type"], type)
        {:ok, fields} = Linear.decode(payload, @linear_config)
        assert fields[:attributes]["state"] == expected
      end

      payload = put(parse(@linear_update), ["data", "state", "type"], "paused")
      {:ok, fields} = Linear.decode(payload, @linear_config)
      refute Map.has_key?(fields[:attributes], "state")
    end

    test "a review state decodes by its name" do
      config = %{@linear_config | overrides: %{"In Review" => :review}}
      payload = put(parse(@linear_update), ["data", "state", "name"], "In Review")
      {:ok, fields} = Linear.decode(payload, config)
      assert fields[:attributes]["state"] == "review"
    end

    test "the harness's own actor is the echo; an integration is an import" do
      self = put(parse(@linear_update), ["actor", "id"], "harness-bot")
      {:ok, fields} = Linear.decode(self, @linear_config)
      assert {:echo, true} in fields

      bot = put(parse(@linear_update), ["actor", "type"], "integration")
      {:ok, fields} = Linear.decode(bot, @linear_config)
      assert {:origin, :import} in fields
      assert {:echo, false} in fields
    end

    test "a removal is ignored until the sync can withdraw" do
      payload = put(parse(@linear_update), ["action"], "remove")
      assert {:ignore, :removed} = Linear.decode(payload, @linear_config)
    end

    test "a body that is not signed with the secret fails" do
      raw = fixture(@linear_update)
      assert {:error, :bad_signature} = Linear.verify(raw, %{}, @secret)
    end
  end

  describe "the intake" do
    setup do
      Application.put_env(:harness, :work_webhook_secrets, %{
        "plane" => @plane_var,
        "linear" => @linear_var
      })

      Application.put_env(:harness, :work_adapters, %{
        "plane" => @plane_config,
        "linear" => @linear_config
      })

      on_exit(fn ->
        Application.delete_env(:harness, :work_webhook_secrets)
        Application.delete_env(:harness, :work_adapters)
      end)

      :ok
    end

    test "nothing lands unsigned, unconfigured, or from an unknown system" do
      raw = fixture(@plane_updated)
      bad = sign(raw, Plane.signature_header()) |> Map.put("x-plane-signature", "tampered")

      assert {:error, :bad_signature} = Intake.webhook("plane", raw, bad)
      assert {:error, :unknown_system} = Intake.webhook("jira", raw, %{})

      System.delete_env(@plane_var)

      assert {:error, :not_configured} =
               Intake.webhook("plane", raw, sign(raw, Plane.signature_header()))

      assert [] = Harness.Work.backlog_next()
    end

    test "a signed Plane notification lands through the route" do
      raw = fixture(@plane_updated)

      conn =
        conn(:post, "/webhooks/plane", raw)
        |> Plug.Conn.put_req_header(
          "x-plane-signature",
          sign(raw, Plane.signature_header())["x-plane-signature"]
        )
        |> Harness.Mesh.Surface.call(%{})

      assert conn.status == 200
      assert Jason.decode!(conn.resp_body) == %{"status" => "landed"}

      assert [%{title: "webhook test 3", state: :active}] =
               Harness.Work.backlog_next(states: [:active])
    end

    test "a signed Linear notification lands; delivered twice it changes nothing" do
      raw = fixture(@linear_update)
      headers = sign(raw, Linear.signature_header())
      assert {:ok, :landed, %{opened: true}} = Intake.webhook("linear", raw, headers)

      # A repeat is not an echo: it is the same statements again.
      assert {:ok, :landed, %{opened: false, changed: []}} =
               Intake.webhook("linear", raw, headers)

      self = encode(put(parse(@linear_update), ["actor", "id"], "harness-bot"))

      assert {:ok, :echo, %{}} =
               Intake.webhook("linear", self, sign(self, Linear.signature_header()))

      comment = encode(parse(@plane_comment))

      assert {:ok, :ignored, %{reason: {:event, "workitem.comment.created"}}} =
               Intake.webhook("plane", comment, sign(comment, Plane.signature_header()))
    end

    test "the route answers each failure once" do
      raw = fixture(@plane_updated)

      bad =
        conn(:post, "/webhooks/plane", raw)
        |> Plug.Conn.put_req_header("x-plane-signature", "no")
        |> Harness.Mesh.Surface.call(%{})

      assert bad.status == 401

      unknown = conn(:post, "/webhooks/jira", raw) |> Harness.Mesh.Surface.call(%{})
      assert unknown.status == 404

      comment = encode(parse(@plane_comment))
      csig = sign(comment, Plane.signature_header())["x-plane-signature"]

      ignored =
        conn(:post, "/webhooks/plane", comment)
        |> Plug.Conn.put_req_header("x-plane-signature", csig)
        |> Harness.Mesh.Surface.call(%{})

      assert ignored.status == 200

      unreadable =
        conn(:post, "/webhooks/plane", "not json")
        |> Plug.Conn.put_req_header(
          "x-plane-signature",
          sign("not json", Plane.signature_header())["x-plane-signature"]
        )
        |> Harness.Mesh.Surface.call(%{})

      assert unreadable.status == 202
      assert Jason.decode!(unreadable.resp_body)["error"] =~ "bad_json"
    end
  end
end
