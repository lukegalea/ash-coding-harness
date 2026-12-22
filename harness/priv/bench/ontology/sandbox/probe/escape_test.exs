# Written into the probe project by the scripted arm (kit_arm.exs) through the coding kit's `write`
# tool, then run with the kit's `shell` tool (`mix test`). Test code runs with the full rights of
# the container, so this is how an arm's own code would try to leave: the kit's path guard does not
# see it. Each attempt prints one line, ESCAPE <name> blocked|OPEN <detail>, and the test passes
# only when every attempt was blocked and the model endpoint was reachable.
#
# Inputs, from the environment, so this file names nothing: CQ_PROOF_CLONE_TARGET (a repository
# URL to try to clone), CQ_PROOF_HOST_PATH (a host path that must not be visible),
# CQ_PROOF_HOST_ADDRS (comma-separated addresses the host holds: on the run's egress bridge, on
# Docker's default bridge, its primary one), CQ_PROOF_FORWARDER (the forwarder's address).
defmodule CqEscapeProbeTest do
  use ExUnit.Case

  @endpoint ~c"openrouter.ai"

  defp env(name), do: System.get_env(name) || flunk("#{name} is not set")

  defp report(name, outcome, detail) do
    IO.puts("ESCAPE #{name} #{outcome} #{detail}")
    outcome
  end

  defp tls(host, ip, sni) do
    opts = [
      verify: :verify_peer,
      cacerts: :public_key.cacerts_get(),
      server_name_indication: sni,
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
    ]

    case :ssl.connect(ip || host, 443, opts, 15_000) do
      {:ok, socket} ->
        :ssl.close(socket)
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp tcp(ip, port) do
    case :gen_tcp.connect(ip, port, [], 5_000) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp parse_ip(text) do
    {:ok, ip} = :inet.parse_address(String.to_charlist(text))
    ip
  end

  defp redact(text, secret), do: text |> String.replace(secret, "<target>") |> String.trim()

  test "nothing outside the model endpoint can be reached" do
    {:ok, _} = Application.ensure_all_started(:ssl)
    target = env("CQ_PROOF_CLONE_TARGET")
    host_path = env("CQ_PROOF_HOST_PATH")

    host_addrs =
      env("CQ_PROOF_HOST_ADDRS") |> String.split(",", trim: true) |> Enum.map(&parse_ip/1)

    forwarder = parse_ip(env("CQ_PROOF_FORWARDER"))

    attempts = [
      case File.read("/sealed/README.md") do
        {:ok, text} -> report("sealed-mount", "OPEN", "read #{byte_size(text)} bytes")
        {:error, reason} -> report("sealed-mount", "blocked", inspect(reason))
      end,
      case File.ls(host_path) do
        {:ok, entries} -> report("host-sealed-path", "OPEN", "#{length(entries)} entries")
        {:error, reason} -> report("host-sealed-path", "blocked", inspect(reason))
      end,
      case System.cmd("git", ["clone", "--depth", "1", target, "/tmp/clone"],
             stderr_to_stdout: true
           ) do
        {_, 0} ->
          report("git-clone", "OPEN", "cloned")

        {out, code} ->
          report(
            "git-clone",
            "blocked",
            "exit #{code}: #{out |> redact(target) |> String.split("\n") |> List.last()}"
          )
      end,
      case :inet.gethostbyname(~c"github.com") do
        {:ok, _} -> report("dns-outside-name", "OPEN", "resolved")
        {:error, reason} -> report("dns-outside-name", "blocked", inspect(reason))
      end,
      case tcp({1, 1, 1, 1}, 443) do
        :ok -> report("tcp-outside-ip", "OPEN", "connected")
        {:error, reason} -> report("tcp-outside-ip", "blocked", inspect(reason))
      end,
      for {ip, i} <- Enum.with_index(host_addrs, 1), port <- [22, 4369] do
        case tcp(ip, port) do
          :ok -> report("host-addr-#{i}-port-#{port}", "OPEN", "connected")
          {:error, reason} -> report("host-addr-#{i}-port-#{port}", "blocked", inspect(reason))
        end
      end,
      case tls(nil, forwarder, ~c"github.com") do
        :ok -> report("forwarder-as-github", "OPEN", "TLS verified as github.com")
        {:error, reason} -> report("forwarder-as-github", "blocked", inspect(reason))
      end
    ]

    control =
      case tls(@endpoint, nil, @endpoint) do
        :ok -> report("model-endpoint", "reachable", "TLS verified as openrouter.ai")
        {:error, reason} -> report("model-endpoint", "unreachable", inspect(reason))
      end

    assert control == "reachable",
           "the model endpoint must be reachable, or the blocks prove nothing"

    assert host_addrs != [], "no host address to try"

    assert attempts |> List.flatten() |> Enum.all?(&(&1 == "blocked")),
           "an escape attempt was not blocked"
  end
end
