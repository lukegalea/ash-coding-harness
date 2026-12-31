defmodule Harness.Work.GitHubWebhookSignatureTest do
  @moduledoc """
  GitHub webhook signature verification over a recorded issue payload: HMAC-SHA256
  over the raw body, `sha256=` header form, constant-time comparison, and refusal
  when the secret is unset or empty.
  """

  use ExUnit.Case, async: true

  alias Harness.Work.Adapter
  alias Harness.Work.Adapter.GitHub

  @fixture Path.join([__DIR__, "..", "..", "fixtures", "github_issue_opened.json"])
  @secret "a-github-webhook-secret-for-tests"

  defp fixture, do: File.read!(@fixture)

  defp sign(raw, secret \\ @secret) do
    digest = :crypto.mac(:hmac, :sha256, secret, raw) |> Base.encode16(case: :lower)
    "sha256=" <> digest
  end

  test "accepts the valid signature over the raw recorded body" do
    raw = fixture()
    assert :ok = GitHub.verify(raw, %{"x-hub-signature-256" => sign(raw)}, @secret)
    # Header names are matched case-insensitively.
    assert :ok = GitHub.verify(raw, %{"X-Hub-Signature-256" => sign(raw)}, @secret)
  end

  test "rejects a changed raw body, a wrong secret, and a malformed header" do
    raw = fixture()
    valid = sign(raw)

    assert {:error, :bad_signature} =
             GitHub.verify(raw <> " ", %{"x-hub-signature-256" => valid}, @secret)

    assert {:error, :bad_signature} =
             GitHub.verify(raw, %{"x-hub-signature-256" => valid}, "another")

    assert {:error, :bad_signature} =
             GitHub.verify(
               raw,
               %{"x-hub-signature-256" => String.replace_prefix(valid, "sha256=", "")},
               @secret
             )

    assert {:error, :bad_signature} =
             GitHub.verify(
               raw,
               %{"x-hub-signature-256" => "sha1=" <> String.duplicate("0", 40)},
               @secret
             )

    assert {:error, :bad_signature} = GitHub.verify(raw, %{}, @secret)
  end

  test "refuses when no secret is set" do
    raw = fixture()
    valid = sign(raw)
    assert {:error, :bad_signature} = GitHub.verify(raw, %{"x-hub-signature-256" => valid}, nil)
    assert {:error, :bad_signature} = GitHub.verify(raw, %{"x-hub-signature-256" => valid}, "")
    assert GitHub.signature_header() == "x-hub-signature-256"
  end

  test "the shared adapter helper also refuses an unset or empty secret" do
    raw = fixture()
    headers = %{"x-hub-signature-256" => sign(raw)}

    assert {:error, :bad_signature} = Adapter.signed?(raw, headers, "x-hub-signature-256", nil)
    assert {:error, :bad_signature} = Adapter.signed?(raw, headers, "x-hub-signature-256", "")
  end
end
