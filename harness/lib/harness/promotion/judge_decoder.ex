defmodule Harness.Promotion.JudgeDecoder do
  @moduledoc """
  The judge as a promotion candidate's decoder: an `AshPromotion.Kind`-conformant
  wrapper around `Harness.Mission.Judge.verdict/3`, unchanged.

  The artifact names the judge by the digest of what it is configured from
  (`AshAcceptance.Judge.versions/1` over `Judge.load/1`, which calls nothing —
  no canary runs here; a candidate is vouched for from configuration, never from
  a live probe). `prepare/2` refuses when the configured judge's digest is not
  the artifact's, when the judge is off, or when the artifact names nothing:
  a slot whose current candidate no longer prepares cannot serve, which is the
  safe failure — the judged stage waits on a person, as it always did when the
  judge was down. The judge's config moving is what the propose path is for
  (a new candidate names the new digest); a slot never quietly serves a judge
  its evidence was not recorded under.

  `evaluate/3` asks the judged criterion through `Harness.Promotion.Question`:
  the judge's own entry is the value, `insufficient`/`unjudged` is `:unknown`
  (the residual route takes it), and a packet that names nothing judgeable is
  refused, never guessed. `agree?/3` is `==` on the verdict entries.
  """

  @behaviour AshPromotion.Kind

  @key "harness.judge"

  @impl true
  def kind, do: :model

  @doc """
  The artifact naming the judge as configured — the seed's initial resident
  (`Harness.Promotion.Seed`). Calls nothing: the digest is over the configured
  components and settings, never over a canary's answers. `{:error, :judge_off}`
  when no judge is configured, so nothing seeds a candidate for a judge the
  host does not run.
  """
  @spec artifact() :: {:ok, map()} | {:error, :judge_off}
  def artifact do
    with {:ok, digest} <- digest() do
      {:ok,
       %{
         "type" => "agent_version",
         "key" => @key,
         "version" => digest,
         "content_hash" => digest,
         "locator" => %{"judge" => "Harness.Mission.Judge"}
       }}
    end
  end

  @impl true
  def prepare(candidate, _ctx) do
    with {:ok, expected} <- artifact_hash(candidate),
         {:ok, actual} <- digest() do
      if expected == actual do
        {:ok, %{digest: actual}}
      else
        {:error, {:judge_changed, expected, actual}}
      end
    end
  end

  @impl true
  def evaluate(_prepared, packet, _ctx) do
    case Harness.Promotion.Question.ask(packet.payload) do
      {:ok, entry} -> {:ok, entry}
      other -> other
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
  def live_shadow?, do: true

  # The digest of the judge as configured: sha256 over the canonical JSON of
  # everything `AshAcceptance.Judge.versions/1` records (components with their
  # pinned digests, the ledger, the settings, the band table, the prompts).
  defp digest do
    config = Application.get_env(:harness, Harness.Mission.Judge, [])[:judge]

    if is_nil(config) do
      {:error, :judge_off}
    else
      with {:ok, judge} <- AshAcceptance.Judge.load(config) do
        {:ok, digest_of(AshAcceptance.Judge.versions(judge))}
      end
    end
  end

  defp digest_of(version_map) do
    Base.encode16(:crypto.hash(:sha256, Jcs.encode(version_map)), case: :lower)
  end

  defp artifact_hash(candidate) do
    case candidate.artifact && candidate.artifact["content_hash"] do
      hash when is_binary(hash) -> {:ok, hash}
      _ -> {:error, {:artifact_missing_hash, @key}}
    end
  end
end
