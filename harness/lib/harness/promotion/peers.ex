defmodule Harness.Promotion.Peers do
  @moduledoc """
  The peer VM a BEAM candidate prepares in (`AshPromotion.Kind.Beam.Builder`,
  `config :ash_promotion, beam_builder:`).

  `build/2` checks out the artifact's `repo` at its `ref` under the Drive
  worktrees (`Harness.Drive.Checkout.create/3` — a worktree, never the
  repository's own tree), compiles it with `mix` through `System.cmd` only,
  and boots a `:peer` node with the built `_build/dev/lib/*/ebin` directories
  on its code path — the arguments the harness's own child BEAMs boot with
  (`test/chaos/support/chaos.exs`): `-pa` per code-path directory, two
  schedulers, `standard_io` connection. The package's Beam decoder then
  verifies the module is loaded there and that its md5 is the artifact's.

  A peer outlives its prepare (the prepared term holds its node); `stop_all/0`
  stops every peer this module booted and removes the worktrees it built from,
  and is registered once per VM at exit. A candidate whose build fails refuses
  at prepare — nothing is remembered broken. A build or boot that dies with its
  VM leaves the worktree for nothing to clean: the Drive worktrees root is the
  scratch space, and a later run's `stop_all/0` or a manual sweep clears it.
  """

  @behaviour AshPromotion.Kind.Beam.Builder

  require Logger

  @impl true
  def build(candidate, _ctx) do
    locator = (candidate.artifact || %{})["locator"] || %{}

    with {:ok, repo} <- required(locator, "repo"),
         {:ok, ref} <- required(locator, "ref") do
      case worktree(repo, ref) do
        {:ok, %{path: path}} ->
          register_tree(path)

          with {:ok, ebins} <- compile(path) do
            boot(ebins)
          end

        {:error, reason} ->
          {:error, {:peer_checkout_failed, reason}}
      end
    end
  end

  @doc "Boots one peer with `ebin_dirs` on its code path. The builder's tested half."
  @spec boot([String.t()]) :: {:ok, %{node: node(), dir: String.t()}} | {:error, term()}
  def boot([]), do: {:error, :peer_no_build}

  def boot(ebin_dirs) when is_list(ebin_dirs) do
    ensure_distribution()
    register_cleanup()

    name = String.to_atom("promotion_peer_#{System.unique_integer([:positive])}")

    args =
      Enum.flat_map(ebin_dirs, fn dir -> [~c"-pa", String.to_charlist(dir)] end) ++
        [~c"+S", ~c"2:2"]

    case :peer.start(%{name: name, args: args, connection: :standard_io, wait_boot: 30_000}) do
      {:ok, pid, node} ->
        register(pid, node)
        {:ok, %{node: node, dir: hd(ebin_dirs)}}

      {:error, reason} ->
        {:error, {:peer_boot_failed, reason}}
    end
  end

  @doc "Stops every peer this module booted and removes the worktrees it built from."
  @spec stop_all() :: :ok
  def stop_all do
    for {_node, pid} <- peers(), is_pid(pid), do: :peer.stop(pid)
    for tree <- trees(), do: File.rm_rf(tree)

    :persistent_term.put({__MODULE__, :peers}, %{})
    :persistent_term.put({__MODULE__, :trees}, %{})
    :ok
  end

  # -- internals ----------------------------------------------------------------

  defp peers, do: :persistent_term.get({__MODULE__, :peers}, %{})

  defp trees do
    :persistent_term.get({__MODULE__, :trees}, %{}) |> Map.keys()
  end

  defp register(pid, node) do
    :persistent_term.put({__MODULE__, :peers}, Map.put(peers(), node, pid))
  end

  defp register_tree(path) do
    trees = :persistent_term.get({__MODULE__, :trees}, %{})
    :persistent_term.put({__MODULE__, :trees}, Map.put(trees, path, true))
  end

  # A worktree of the candidate's repo at its ref, under the Drive worktrees.
  defp worktree(repo, ref) do
    Harness.Drive.Checkout.create(repo, key(), base: ref)
  end

  defp key, do: "promotion-peer-" <> Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)

  # `mix deps.get` then `mix compile`, System.cmd only — the built dirs are
  # the image the peer boots from. MIX_ENV is pinned to dev: the artifact's
  # md5 must name one build, not the caller's environment. The candidate repo
  # is the harness's layout (the mix project at `<worktree>/harness`) or a
  # flat mix project.
  defp compile(path) do
    app = mix_project_dir(path)
    env = %{"MIX_ENV" => "dev"}

    with {:ok, deps_out} <- mix(app, ["deps.get"], env),
         {:ok, _compile_out} <- mix(app, ["compile"], env) do
      Logger.debug("promotion peer built #{path}: #{deps_out}")

      ebins = Path.wildcard(Path.join([app, "_build", "dev", "lib", "*", "ebin"]))
      if ebins == [], do: {:error, {:peer_no_build, path}}, else: {:ok, ebins}
    end
  end

  defp mix_project_dir(path) do
    if File.exists?(Path.join([path, "harness", "mix.exs"])) do
      Path.join(path, "harness")
    else
      path
    end
  end

  defp mix(cwd, args, env) do
    case System.cmd("mix", args, cd: cwd, env: env, stderr_to_stdout: true) do
      {out, 0} -> {:ok, out}
      {out, code} -> {:error, {:peer_build_failed, {args, code, tail(out)}}}
    end
  end

  defp tail(out) do
    out |> String.trim_trailing() |> String.split("\n") |> Enum.take(-10) |> Enum.join("\n")
  end

  defp required(map, key) do
    case map[key] do
      value when is_binary(value) and value != "" -> {:ok, value}
      _ -> {:error, {:artifact_missing_locator, key}}
    end
  end

  # One registration per VM; a peer outliving the test VM is stopped here.
  defp register_cleanup do
    unless :persistent_term.get({__MODULE__, :cleanup_registered}, false) do
      System.at_exit(fn _status -> stop_all() end)
      :persistent_term.put({__MODULE__, :cleanup_registered}, true)
    end
  end

  defp ensure_distribution do
    if not Node.alive?() do
      if System.find_executable("epmd"), do: System.cmd("epmd", ["-daemon"])

      Process.sleep(100)
      name = String.to_atom("harness_promotion_#{System.unique_integer([:positive])}")
      {:ok, _} = Node.start(name, :shortnames)
    end

    :ok
  end
end
