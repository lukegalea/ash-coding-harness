defmodule Harness.Drive.Port do
  @moduledoc """
  The port-contract client (`docs/design/p2p-port-contract.md`): one way to
  reach a candidate system in a workspace — the executable `bin/p2p` at the
  workspace root, one verb, its positional arguments, and the JSON parameters
  as the last argument; exactly one JSON document on stdout; the contract's
  exit codes.

  Checks and verifiers call this rather than shelling out by hand, so the
  contract's I/O rules live in one place:

  | Exit | Meaning | Return |
  |---|---|---|
  | 0 | ok | `{:ok, decoded}` — stdout must be one JSON document |
  | 3 | refused by policy | `{:refused, code, message}` |
  | 4 | not found | `{:not_found, code, message}` |
  | other non-zero | contract or candidate error | `{:port_error, exit, code, message}` |
  | — | empty or unparsable stdout, a missing or non-executable `bin/p2p`, a timeout | `{:error, reason}` |

  An answer the port could not give is `{:error, _}` or `{:not_found, _}`, never a value a check
  could mistake for a measured one (the ontology grader's rule: unknown is never `in`).

  The port runs as a harness child (`Harness.Execution.ChildEnv`): no inherited
  harness variables or credentials, the strict profile's clean list, and its own
  process view through the `sh` shim where the host allows one. `:env` entries
  are passed as extra variables on top of that environment.
  """

  @default_timeout_ms 180_000

  @doc "Does the workspace carry the port? A non-executable `bin/p2p` is no port."
  @spec port?(String.t()) :: boolean()
  def port?(root) when is_binary(root) do
    case File.stat(Path.join(root, "bin/p2p")) do
      {:ok, %{type: :regular, mode: mode}} -> Bitwise.band(mode, 0o111) != 0
      _ -> false
    end
  end

  @doc """
  One port call. `verb` is the contract verb (`ask`, `audit`, `explain`,
  `show`, `setup`, `import`, `request`, `approve`); `positional` its
  positional tokens in order; `params` the JSON parameters object (a map,
  serialised here) or nil. `opts`: `:env` — a map of extra environment
  variables (`P2P_DATABASE_URL`, `P2P_NOW`, `P2P_TEST`), `:timeout_ms`
  (#{@default_timeout_ms}).
  """
  @spec call(String.t(), String.t(), [String.t()], map() | nil, keyword()) ::
          {:ok, term()}
          | {:refused, String.t(), String.t() | nil}
          | {:not_found, String.t(), String.t() | nil}
          | {:port_error, integer(), String.t() | nil, String.t() | nil}
          | {:error, term()}
  def call(root, verb, positional, params, opts \\ [])
      when is_binary(root) and is_binary(verb) and is_list(positional) do
    exe = Path.join(root, "bin/p2p")
    timeout = opts[:timeout_ms] || @default_timeout_ms

    cond do
      not port?(root) ->
        {:error, {:no_port, root}}

      params != nil and not is_map(params) ->
        {:error, {:bad_params, params}}

      true ->
        argv = [verb] ++ positional ++ params_token(params)
        closed? = opts[:closed_view] in [true, "closed", :closed]
        run(exe, argv, root, opts[:env] || %{}, timeout, closed?)
    end
  end

  defp params_token(nil), do: []
  defp params_token(map) when is_map(map), do: [Jason.encode!(map)]

  # The contract's per-call time limit. `System.cmd` takes no deadline on
  # this runtime, so the call runs in a task that a hang cannot outwait:
  # past the limit the task is killed and the call is a timeout.
  #
  # The launcher is an outer `/bin/sh` that execs an inner `sh -c`: the inner
  # `sh` is resolved through ChildEnv's shim, so the port runs in the child's
  # environment and (where the host allows) its own process view.
  defp run(exe, argv, root, env, timeout, closed?) do
    inner = Enum.map_join([exe | argv], " ", &quote_shell/1)
    full = "cd #{quote_shell(root)} && exec sh -c #{quote_shell("exec " <> inner)}"

    task =
      Task.async(fn ->
        System.cmd("/bin/sh", ["-c", full],
          env:
            Harness.Execution.ChildEnv.for_child(
              extra: env_pairs(env),
              closed_view: closed?,
              worktree: if(closed?, do: root)
            )
        )
      end)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, {stdout, 0}} ->
        decode_ok(stdout)

      {:ok, {stdout, 3}} ->
        with {:ok, code, message} <- error_parts(stdout), do: {:refused, code, message}

      {:ok, {stdout, 4}} ->
        with {:ok, code, message} <- error_parts(stdout), do: {:not_found, code, message}

      {:ok, {stdout, exit}} when is_integer(exit) ->
        with {:ok, code, message} <- error_parts(stdout),
             do: {:port_error, exit, code, message}

      {:ok, {_stdout, spawn_error}} when is_binary(spawn_error) ->
        {:error, {:spawn_failed, spawn_error}}

      nil ->
        {:error, {:timeout, timeout}}
    end
  rescue
    e in ErlangError -> {:error, {:spawn_failed, Exception.message(e)}}
  end

  defp env_pairs(env) do
    for {name, value} <- env, is_binary(value), do: {to_string(name), value}
  end

  defp quote_shell(word), do: "'" <> String.replace(word, "'", "'\\''") <> "'"

  # Exit 0: exactly one JSON document. Empty stdout is read as no output;
  # output that does not parse is not an answer.
  defp decode_ok(""), do: {:error, :no_output}

  defp decode_ok(stdout) do
    case Jason.decode(stdout) do
      {:ok, decoded} -> {:ok, decoded}
      _ -> {:error, {:not_json, stdout}}
    end
  end

  # A non-zero exit carries `{"error": {"code": .., "message": ..}}` on
  # stdout. A body that does not parse is a contract violation of its own.
  defp error_parts(""), do: {:error, :no_error_body}

  defp error_parts(stdout) do
    case Jason.decode(stdout) do
      {:ok, %{"error" => %{"code" => code} = error}} ->
        {:ok, code, Map.get(error, "message")}

      _ ->
        {:error, {:bad_error_body, stdout}}
    end
  end
end
