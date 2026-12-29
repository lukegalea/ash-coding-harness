defmodule Harness.Work.EgressTest.Capture do
  @moduledoc false
  @behaviour Plug

  def init(opts), do: opts

  def call(conn, {agent, status, reply}) do
    {:ok, body, conn} = Plug.Conn.read_body(conn)

    Agent.update(agent, fn seen ->
      [
        %{
          method: conn.method,
          path: conn.request_path,
          headers: Map.new(conn.req_headers),
          body: Jason.decode!(body)
        }
        | seen
      ]
    end)

    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.resp(status, Jason.encode!(reply))
  end
end

defmodule Harness.Work.EgressTest do
  @moduledoc """
  The other half of the work-item sync (#174): what the harness states is
  written out to each system the item is named in. The HTTP calls go through
  `Req.Test` stubs that record every request, so each write's method, path,
  headers and body are asserted without a network.
  """
  use ExUnit.Case, async: false

  alias Harness.Repo
  alias Harness.Work
  alias Harness.Work.{Egress, Intake, Land, Outbound}

  require Ash.Query

  @secret "a-webhook-secret-for-tests"
  @plane_secret_var "HARNESS_TEST_PLANE_WEBHOOK_SECRET"
  @linear_secret_var "HARNESS_TEST_LINEAR_WEBHOOK_SECRET"
  @plane_token_var "HARNESS_TEST_PLANE_TOKEN"
  @linear_token_var "HARNESS_TEST_LINEAR_TOKEN"
  @plane_token "a-plane-api-key"
  @linear_token "a-linear-api-key"

  @state_started "067b88e5-304b-4221-ba09-94340dcc36e5"
  @project "59e3be42-87ec-4950-99a3-ae639cf2b089"
  @item "775c5716-5302-4617-bb9f-2cd843911268"
  @linear_item "539068e2-ae88-4d09-bd75-22eb4a59612f"
  @plane_version "2026-03-31T12:00:00.000000+00:00"
  @linear_version "2026-03-31T12:00:01.000Z"

  @plane_updated Path.join([__DIR__, "..", "..", "fixtures", "plane_workitem_updated.json"])

  @plane_states %{"active" => "st-active", "done" => "st-done"}
  @linear_states %{"active" => "lin-active"}

  setup do
    {:ok, _} = Application.ensure_all_started(:harness)
    clean()

    System.put_env([
      {@plane_secret_var, @secret},
      {@linear_secret_var, @secret},
      {@plane_token_var, @plane_token},
      {@linear_token_var, @linear_token}
    ])

    Application.put_env(:harness, :work_webhook_secrets, %{
      "plane" => @plane_secret_var,
      "linear" => @linear_secret_var
    })

    Application.put_env(:harness, :work_adapters, %{
      "plane" => %{
        state_groups: %{@state_started => "started"},
        state_names: %{@state_started => "In Progress"},
        overrides: %{},
        self_user_id: "harness-bot",
        egress: %{
          workspace: "acme",
          token_var: @plane_token_var,
          state_ids: %{@project => @plane_states},
          req_name: :plane_egress
        }
      },
      "linear" => %{
        overrides: %{},
        self_actor_id: "harness-bot",
        egress: %{
          token_var: @linear_token_var,
          state_ids: %{"ENG" => @linear_states},
          req_name: :linear_egress
        }
      }
    })

    {:ok, plane} = Agent.start_link(fn -> [] end)
    {:ok, linear} = Agent.start_link(fn -> [] end)
    Req.Test.stub(:plane_egress, {Harness.Work.EgressTest.Capture, {plane, 200, plane_reply()}})

    Req.Test.stub(
      :linear_egress,
      {Harness.Work.EgressTest.Capture, {linear, 200, linear_reply()}}
    )

    on_exit(fn ->
      for name <- [@plane_secret_var, @linear_secret_var, @plane_token_var, @linear_token_var],
          do: System.delete_env(name)

      Application.delete_env(:harness, :work_webhook_secrets)
      Application.delete_env(:harness, :work_adapters)
      clean()
    end)

    {:ok, plane: plane, linear: linear}
  end

  defp clean do
    for table <- ~w(work_assertions work_outbound work_refs work_items) do
      Ecto.Adapters.SQL.query!(Repo, "DELETE FROM #{table}", [])
    end
  end

  defp plane_reply,
    do: %{"id" => @item, "name" => "webhook test 3", "updated_at" => @plane_version}

  defp linear_reply,
    do: %{
      "data" => %{
        "issueUpdate" => %{"success" => true, "issue" => %{"updatedAt" => @linear_version}}
      }
    }

  defp requests(nil), do: []

  defp requests(agent), do: Agent.get(agent, &Enum.reverse/1)

  defp pushed(results, system), do: Enum.find(results, &(&1.system == system))

  defp restub(name, agent, status, reply),
    do: Req.Test.stub(name, {Harness.Work.EgressTest.Capture, {agent, status, reply}})

  defp plane_item do
    assert {:ok, landed} =
             Land.land(@plane_updated |> File.read!() |> Jason.decode!() |> decode())

    Work.link(landed.item, "linear", "ENG", @linear_item, external_key: "ENG-1778")
    landed.item
  end

  defp decode(payload) do
    {:ok, fields} = Harness.Work.Adapter.Plane.decode(payload, Intake.config("plane"))
    fields
  end

  defp outbound(item_id) do
    Outbound
    |> Ash.Query.filter(item_id == ^item_id)
    |> Ash.read!(authorize?: false)
    |> Enum.sort_by(& &1.system)
  end

  defp webhook(version) do
    payload =
      @plane_updated
      |> File.read!()
      |> Jason.decode!()
      |> put_in(["data", "updated_at"], version)

    raw = Jason.encode!(payload)

    sig =
      Base.encode16(:crypto.mac(:hmac, :sha256, @secret, raw), case: :lower)

    Intake.webhook("plane", raw, %{"x-plane-signature" => sig})
  end

  describe "what goes out" do
    test "a claim writes the state to each system the item is named in", ctx do
      item = plane_item()
      assert {:ok, claimed} = Work.claim(item, Ash.UUID.generate())
      assert claimed.state == :active

      assert %{status: :written, version: @linear_version} = pushed(claimed.pushed, "linear")
      assert %{status: :written, version: @plane_version} = pushed(claimed.pushed, "plane")

      [plane] = requests(ctx.plane)

      assert plane.method == "PATCH"
      assert plane.path == "/api/v2/workspaces/acme/projects/#{@project}/work-items/#{@item}/"
      assert plane.headers["x-api-key"] == @plane_token
      assert plane.body == %{"state_id" => "st-active"}

      [linear] = requests(ctx.linear)
      assert linear.method == "POST"
      assert linear.headers["authorization"] == "Bearer " <> @linear_token
      assert linear.body["variables"] == %{"id" => @linear_item, "stateId" => "lin-active"}
      assert linear.body["query"] =~ "issueUpdate"

      assert [
               %{system: "linear", source_version: @linear_version, operation: "update"},
               %{system: "plane", source_version: @plane_version}
             ] =
               Enum.sort_by(outbound(item.id), & &1.system)
    end

    test "the system reporting that write back is the echo", _ctx do
      item = plane_item()
      {:ok, claimed} = Work.claim(item, nil)
      assert %{status: :written, version: @plane_version} = pushed(claimed.pushed, "plane")

      # The version the stub read back is what the ingress recognises.
      assert {:ok, :echo, %{}} = webhook(@plane_version)

      # A later real change from the same system is not an echo.
      assert {:ok, :landed, %{changed: []}} = webhook("2026-04-01T00:00:00.000000+00:00")
      assert %{state: :active} = Repo.get!(Harness.Work.Item, item.id)
    end

    test "a person's title is never written over", ctx do
      item = plane_item()
      assert {:ok, %{pushed: []}} = Work.update(item, %{"title" => "the harness's idea"})
      assert requests(ctx.plane) == []
    end

    test "nothing goes out that is not the harness's standing statement", ctx do
      item = plane_item()
      assert {:ok, []} = Egress.push(item, ["state"])
      assert requests(ctx.plane) == []
    end

    test "push: false states without writing out", ctx do
      item = plane_item()
      assert {:ok, %{state: :active, pushed: []}} = Work.claim(item, nil, push: false)
      assert requests(ctx.plane) == []
    end
  end

  describe "what cannot be written" do
    test "a state the system has no column for is not written as a guess", ctx do
      item = plane_item()
      assert {:ok, %{state: :review, pushed: pushed}} = Work.update(item, %{"state" => "review"})

      assert %{system: "plane", status: :failed, reason: {:unmapped_state, "review"}} =
               pushed(pushed, "plane")

      assert %{system: "linear", status: :failed, reason: {:unmapped_state, "review"}} =
               pushed(pushed, "linear")

      assert requests(ctx.plane) == []
      assert requests(ctx.linear) == []
    end

    test "a system with no egress configured is skipped", ctx do
      item = plane_item()
      config = Intake.config("linear")
      put_config("linear", Map.delete(config, :egress))

      assert {:ok, %{pushed: pushed}} = Work.claim(item, nil)

      assert %{system: "linear", status: :skipped, reason: :no_egress_config} =
               pushed(pushed, "linear")

      assert [%{system: "plane", status: :written}] =
               Enum.reject(pushed, &(&1.status == :skipped))

      assert requests(ctx.linear) == []
    end

    test "a write the system refuses is recorded and reported, and the statement stands", ctx do
      item = plane_item()
      restub(:plane_egress, ctx.plane, 500, %{"error" => "boom"})

      assert {:ok, %{state: :active, pushed: pushed}} = Work.claim(item, nil)
      assert %{system: "plane", status: :failed, reason: {:http, 500}} = pushed(pushed, "plane")

      rows = outbound(item.id) |> Enum.filter(&(&1.system == "plane"))

      IO.inspect(Enum.map(rows, &{&1.delivery_key, &1.source_version}),
        label: "REFUSED-PLANE-ROWS"
      )

      assert [%{system: "plane", source_version: nil}] = rows
    end

    test "a missing credential writes nothing and says so", ctx do
      item = plane_item()
      System.delete_env(@plane_token_var)

      assert {:ok, %{pushed: pushed}} = Work.claim(item, nil)

      assert %{system: "plane", status: :failed, reason: :not_configured} =
               pushed(pushed, "plane")

      assert requests(ctx.plane) == []
    end
  end

  defp put_config(system, config) do
    adapters = Application.get_env(:harness, :work_adapters)
    Application.put_env(:harness, :work_adapters, Map.put(adapters, system, config))
  end
end
