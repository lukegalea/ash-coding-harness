defmodule Harness.Work.Adapter.GitHub do
  @moduledoc """
  GitHub's read-only work adapter (the signature half is here first).

  GitHub signs each webhook body with HMAC-SHA256 over the exact bytes it
  sends and puts the digest in `X-Hub-Signature-256` as `sha256=<hex>`. The
  adapter compares the digest in constant time over the raw body and refuses
  an empty or missing secret: an intake that cannot check a signature is
  closed, not open.

  Reads will go through the pinned `ash_operations_github` operations when
  they land; there are no HTTP calls here and no write path. The decode and
  write callbacks of `Harness.Work.Adapter` are intentionally not declared
  until the read adapter lands, so nothing can mistake this for a writable
  source.
  """

  @header "x-hub-signature-256"

  @doc "The header GitHub signs a webhook delivery with."
  @spec signature_header() :: String.t()
  def signature_header, do: @header

  @doc """
  Verifies a GitHub webhook signature over `raw_body` in constant time.
  Refuses when the secret is unset/empty, the header is missing, it is not
  `sha256=<64 hex>`, or the digest does not match.
  """
  @spec verify(binary(), map(), binary() | nil) :: :ok | {:error, :bad_signature}
  def verify(raw_body, headers, secret)
      when is_binary(raw_body) and is_map(headers) and is_binary(secret) and
             byte_size(secret) > 0 do
    with value when is_binary(value) <- header(headers, @header),
         "sha256=" <> signature <- value,
         true <- byte_size(signature) == 64,
         expected =
           :crypto.mac(:hmac, :sha256, secret, raw_body)
           |> Base.encode16(case: :lower),
         true <- Plug.Crypto.secure_compare(String.downcase(signature), expected) do
      :ok
    else
      _ -> {:error, :bad_signature}
    end
  end

  def verify(_raw_body, _headers, _secret), do: {:error, :bad_signature}

  defp header(headers, name) do
    Enum.find_value(headers, fn
      {key, value} when is_binary(key) and is_binary(value) ->
        if String.downcase(key) == name, do: value

      _ ->
        nil
    end)
  end
end
