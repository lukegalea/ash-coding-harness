defmodule Harness.Drive.PortTest do
  @moduledoc """
  The port-contract client (`Harness.Drive.Port`) against stub candidates:
  one JSON document on stdout, the contract's exit codes, and the failures
  that must stay failures — an unmeasured port is never a value.
  """

  use ExUnit.Case, async: true

  alias Harness.Drive.Port

  @tag_ok ~s({"answer": {"status": "open"}, "evidence": []})
  @tag_err ~s({"error": {"code": "not_authorised", "message": "not the approver"}})
  @tag_missing ~s({"error": {"code": "unknown_subject", "message": "no such item"}})

  setup do
    dir = Path.join(System.tmp_dir!(), "harness-port-test-" <> Ecto.UUID.generate())
    File.mkdir_p!(Path.join(dir, "bin"))
    on_exit(fn -> File.rm_rf(dir) end)

    %{dir: dir}
  end

  # The stub prints the body on stdout and exits with the body's own
  # `--exit N` marker, or 0 without one.
  defp write_port(dir, body_with_exit) do
    {exit_code, body} =
      case String.split(body_with_exit, "--exit ") do
        [body, code] -> {String.to_integer(String.trim(code)), body}
        [body] -> {0, body}
      end

    path = Path.join(dir, "bin/p2p")

    File.write!(
      path,
      "#!/bin/sh\ncat <<'JSON'\n" <>
        body <> "\nJSON\nexit " <> Integer.to_string(exit_code) <> "\n"
    )

    File.chmod!(path, 0o755)
    dir
  end

  describe "port?/1" do
    test "an executable bin/p2p is a port", %{dir: dir} do
      assert Port.port?(write_port(dir, @tag_ok))
    end

    test "a non-executable bin/p2p is no port", %{dir: dir} do
      path = Path.join(dir, "bin/p2p")
      File.write!(path, "#!/bin/sh\nexit 0\n")
      File.chmod!(path, 0o644)
      refute Port.port?(dir)
    end

    test "no bin/p2p is no port", %{dir: dir} do
      refute Port.port?(dir)
    end
  end

  describe "call/5" do
    test "exit 0 with one JSON document is the answer", %{dir: dir} do
      assert {:ok, %{"answer" => %{"status" => "open"}}} =
               Port.call(write_port(dir, @tag_ok), "ask", ["CQ-1.01"], %{"as_of" => "2030-01-01"})
    end

    test "the params object rides as the last argument and env reaches the port", %{dir: dir} do
      dir
      |> write_port(~s({"argv": ARGV, "now": ENVNOW}))
      |> replace_port_body()

      assert {:ok, %{"argv" => argv, "now" => now}} =
               Port.call(dir, "ask", ["CQ-1.01"], %{"as_of" => "2030-01-01"},
                 env: %{"P2P_NOW" => "2029-12-31T00:00:00Z"}
               )

      assert List.last(argv) == ~s({"as_of":"2030-01-01"})
      assert now == "2029-12-31T00:00:00Z"
    end

    test "exit 3 is a policy refusal with its code and message", %{dir: dir} do
      assert {:refused, "not_authorised", "not the approver"} =
               Port.call(write_port(dir, @tag_err <> " --exit 3"), "approve", ["req-1"], nil)
    end

    test "exit 4 is not found", %{dir: dir} do
      assert {:not_found, "unknown_subject", "no such item"} =
               Port.call(write_port(dir, @tag_missing <> " --exit 4"), "ask", ["CQ-9.99"], nil)
    end

    test "another non-zero exit is a port error", %{dir: dir} do
      body = ~s({"error": {"code": "internal", "message": "boom"}}) <> " --exit 1"

      assert {:port_error, 1, "internal", "boom"} =
               Port.call(write_port(dir, body), "setup", [], nil)
    end

    test "an empty stdout is no answer", %{dir: dir} do
      path = Path.join(dir, "bin/p2p")
      File.write!(path, "#!/bin/sh\nexit 0\n")
      File.chmod!(path, 0o755)

      assert {:error, :no_output} = Port.call(dir, "ask", ["CQ-1.01"], nil)
    end

    test "stdout that is not JSON is not an answer", %{dir: dir} do
      path = Path.join(dir, "bin/p2p")
      File.write!(path, "#!/bin/sh\necho 'compiling the world...'; echo '{\"ok\": true}'")
      File.chmod!(path, 0o755)

      assert {:error, {:not_json, out}} = Port.call(dir, "ask", ["CQ-1.01"], nil)
      assert out =~ "compiling the world"
    end

    test "a non-zero exit without an error body is a contract violation", %{dir: dir} do
      path = Path.join(dir, "bin/p2p")
      File.write!(path, "#!/bin/sh\nexit 3\n")
      File.chmod!(path, 0o755)

      assert {:error, :no_error_body} = Port.call(dir, "approve", ["req-1"], nil)

      # A body that does not parse is the same violation, named differently.
      File.write!(path, "#!/bin/sh\necho not-json; exit 3\n")
      File.chmod!(path, 0o755)

      assert {:error, {:bad_error_body, "not-json\n"}} = Port.call(dir, "approve", ["req-1"], nil)
    end

    test "a workspace with no port is refused before any call", %{dir: dir} do
      assert {:error, {:no_port, ^dir}} = Port.call(dir, "ask", ["CQ-1.01"], nil)
    end

    test "params that are not a map are refused without a call", %{dir: dir} do
      write_port(dir, @tag_ok)
      assert {:error, {:bad_params, "nope"}} = Port.call(dir, "ask", ["CQ-1.01"], "nope")
    end
  end

  # The argv/env echo port: python prints the call's own argv and one env
  # var as one JSON document.
  defp replace_port_body(dir) do
    path = Path.join(dir, "bin/p2p")

    script = """
    #!/usr/bin/env python3
    import json, os, sys
    print(json.dumps({"argv": sys.argv[1:], "now": os.environ.get("P2P_NOW", "")}))
    """

    File.write!(path, script)
    File.chmod!(path, 0o755)
    dir
  end
end
