defmodule Harness.Mission.Sandbox.SshLiveTest do
  @moduledoc """
  The SSH transport against the real sandbox runner. NOT part of the default
  run (`@moduletag :live_sandbox`; excluded in test_helper.exs): it needs the
  host's runner configuration (HARNESS_SANDBOX_SSH_* in the environment) and
  the network, and it spends a real sandbox run of the image's package.

  Run it with the package checked out at a commit whose mix.lock matches the
  runner's image:

      HARNESS_SANDBOX_LIVE_REPO=/path/to/package \\
        mix test --only live_sandbox test/harness/mission/sandbox_ssh_live_test.exs
  """
  use ExUnit.Case, async: false

  alias Harness.Mission.Sandbox

  @moduletag :live_sandbox

  test "a real sandbox check on the runner passes and destroys its sandbox" do
    # From application config (runtime.exs reads HARNESS_SANDBOX_LIVE_REPO):
    # the suite's hygiene rules keep tests off the process environment.
    repo = Sandbox.Ssh.config()[:live_repo]

    assert Sandbox.Ssh.configured?(),
           "set HARNESS_SANDBOX_SSH_HOST/KEY/KNOWN_HOSTS (host config) to run the live check"

    assert is_binary(repo) and File.dir?(repo),
           "set HARNESS_SANDBOX_LIVE_REPO to the package checkout the image was built from"

    Application.put_env(:harness, :sandbox_transport, Sandbox.Ssh)

    record = Sandbox.run_check(repo, %{"id" => "live-1", "check" => "test", "deadline_s" => 600})

    assert is_map(record), "the runner returned no verdict: #{inspect(record)}"
    assert record["evidence"] == "sandbox"
    assert record["sandbox"]["state"] == "passed"
    assert record["sandbox"]["destroyed"] == true
    assert record["sandbox"]["reported"]["passed"] >= 1
  end
end
