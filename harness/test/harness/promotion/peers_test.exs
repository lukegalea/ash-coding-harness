defmodule Harness.Promotion.PeersTest do
  @moduledoc """
  The peer builder (`Harness.Promotion.Peers`, `AshPromotion.Kind.Beam.Builder`):
  a worktree of the candidate's repo at its ref under the Drive worktrees,
  compiled with `mix` through `System.cmd` only, and a `:peer` node booted with
  the built `_build/dev/lib/*/ebin` directories on its code path — the module
  answers from the peer, not this VM. The fixture is a tiny no-dependency Elixir
  app in a scratch git repository, so the builder's real path (checkout →
  compile → boot) runs in seconds.
  """

  use ExUnit.Case, async: false

  alias Harness.Drive.Checkout
  alias Harness.Promotion.Peers

  @app_name :peer_fixture
  @mod Harness.PeerFixture.Route

  setup do
    dir = Harness.TestTmp.setup_dir("promotion-peer-fixture")
    refs = fixture_repo(dir)

    on_exit(fn -> Peers.stop_all() end)

    %{refs: refs}
  end

  test "a candidate's module answers from the peer, built at its ref", %{refs: refs} do
    assert {:ok, %{node: node, dir: dir}} = Peers.build(artifact(locator(refs.v1)), %{})

    assert dir =~ "_build/dev/lib"
    assert node != node()

    # The module is loaded on the peer and answers there.
    assert {:module, @mod} = :erpc.call(node, :code, :ensure_loaded, [@mod])
    assert {:ok, :routine} = :erpc.call(node, @mod, :route, [%{"amount_cents" => 5_000}])
    assert {:ok, :review} = :erpc.call(node, @mod, :route, [%{"amount_cents" => 50_000}])
    assert :unknown = :erpc.call(node, @mod, :route, [%{}])

    # The worktree the peer was built from sits under the Drive worktrees.
    assert {:ok, worktrees} = File.ls(Checkout.root())
    assert Enum.any?(worktrees, &String.starts_with?(&1, "promotion-peer-"))
  end

  test "a second ref builds a peer holding that ref's bytes", %{refs: refs} do
    assert {:ok, %{node: node}} = Peers.build(artifact(locator(refs.v2)), %{})

    assert {:ok, :fast_path} = :erpc.call(node, @mod, :route, [%{"amount_cents" => 5_000}])
  end

  test "a locator without a repo is refused at the builder" do
    assert {:error, {:artifact_missing_locator, "repo"}} = Peers.build(artifact(%{}), %{})
  end

  test "stop_all stops every peer this module booted", %{refs: refs} do
    assert {:ok, %{node: node}} = Peers.build(artifact(locator(refs.v1)), %{})
    assert Node.ping(node) == :pong

    :ok = Peers.stop_all()
    assert Node.ping(node) != :pong
  end

  # -- the fixture -------------------------------------------------------------

  defp artifact(locator) do
    %{
      artifact: %{
        "type" => "module",
        "key" => "Harness.PeerFixture.Route",
        "version" => "test",
        "content_hash" => "unused-here",
        "locator" => locator
      }
    }
  end

  defp locator(ref), do: %{"repo" => ref.repo, "ref" => ref.sha}

  # A scratch git repo: a no-dependency mix app whose module answers by amount.
  # v2's first clause answers every integer amount with a fast path, so the two
  # refs' bytes genuinely differ.
  defp fixture_repo(dir) do
    repo = Path.join(dir, "fixture")
    File.mkdir_p!(Path.join([repo, "lib"]))
    git!(repo, ["init", "-q"])

    File.write!(Path.join(repo, "mix.exs"), mix_exs())

    v1 = route_source(:v1)
    File.write!(Path.join(repo, "lib", "route.ex"), v1)
    git!(repo, ["add", "-A"])
    git!(repo, ["-c", "user.email=t@t", "-c", "user.name=t", "commit", "-qm", "v1"])

    v1_sha = git!(repo, ["rev-parse", "HEAD"]) |> String.trim()

    File.write!(Path.join(repo, "lib", "route.ex"), route_source(:v2))
    git!(repo, ["add", "-A"])
    git!(repo, ["-c", "user.email=t@t", "-c", "user.name=t", "commit", "-qm", "v2"])

    v2_sha = git!(repo, ["rev-parse", "HEAD"]) |> String.trim()

    %{v1: %{repo: repo, sha: v1_sha}, v2: %{repo: repo, sha: v2_sha}}
  end

  defp mix_exs do
    """
    defmodule PeerFixture.MixProject do
      use Mix.Project

      def project do
        [
          app: #{inspect(@app_name)},
          version: "0.1.0",
          elixir: "~> 1.20"
        ]
      end

      def application do
        [extra_applications: [:logger]]
      end
    end
    """
  end

  defp route_source(:v1) do
    """
    defmodule #{@mod} do
      def route(%{"amount_cents" => cents}) when is_integer(cents) and cents >= 20_000 do
        {:ok, :review}
      end

      def route(%{"amount_cents" => cents}) when is_integer(cents) do
        {:ok, :routine}
      end

      def route(_payload), do: :unknown
    end
    """
  end

  defp route_source(:v2) do
    """
    defmodule #{@mod} do
      def route(%{"amount_cents" => cents}) when is_integer(cents) do
        {:ok, :fast_path}
      end

      def route(_payload), do: :unknown
    end
    """
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    out
  end
end
