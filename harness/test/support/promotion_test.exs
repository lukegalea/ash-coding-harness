# The scripted decoder the promotion slot round-trip uses: answers keyed by the
# canonical JSON of the packet payload, `__unknown__` marks an unknown. The same
# shape the package's own test host scripts (`Promotion.Test.Decoder`).
#
# `prepare/2` returns the artifact's content hash, so `:verify` double-checks
# what it loaded against the artifact — the discipline the pinned package's
# `AshPromotion.Changes.Verify` expects of a decoder that can vouch for its load.
defmodule Harness.Promotion.Test.Decoder do
  @moduledoc false

  @behaviour AshPromotion.Kind

  @impl true
  def kind, do: :model

  @impl true
  def prepare(candidate, _ctx) do
    case candidate.artifact && candidate.artifact["content_hash"] do
      hash when is_binary(hash) -> {:ok, hash}
      _ -> {:error, {:artifact_missing_hash, "test.decoder"}}
    end
  end

  @impl true
  def evaluate(_prepared, packet, ctx) do
    answers = get_in(ctx, [:decoder_opts, "answers"]) || %{}

    case answers[Jcs.encode(packet.payload)] do
      "__unknown__" -> :unknown
      nil -> {:error, {:unscripted_payload, packet.payload}}
      value -> {:ok, value}
    end
  end

  @impl true
  def agree?(value, other, _ctx), do: value == other

  @impl true
  def activate(_prepared, _ctx), do: :ok

  @impl true
  def references(_prepared, _ctx), do: 0

  @impl true
  def release(_prepared, _ctx), do: :ok

  @impl true
  def live_shadow?, do: false
end

defmodule Harness.Promotion.Test.JudgeComponent do
  @moduledoc false

  def configure(opts), do: {:ok, opts |> Keyword.delete(:digest) |> Map.new()}
end
