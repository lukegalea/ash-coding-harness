defmodule Harness.Promotion.Seed do
  @moduledoc """
  The boot seed of the slot `mission.judge.admission` (`docs/design/
  2026-12-30-promotion-slots.md`): the slot opens with the judge as its
  initial resident, so a deployment carries the slot the same way it carries
  its migrations.

  Why not the migration itself: the slot row's contract digest is stamped by
  the package's own change (`AshPromotion.Changes.ContractDigest` — a
  migration must not replicate a package's digest), and the judge candidate's
  artifact hash is derived from the judge's configuration at runtime. So the
  migration creates the tables, and `ensure/0` — idempotent, cheap, never
  raising — runs at application start and in tests: it opens the slot if it
  is missing, and when the judge is configured and the slot has no resident,
  it proposes the judge candidate (`Harness.Promotion.JudgeDecoder.artifact/0`)
  and admits it through the slot's seed-only act. With the judge off the slot
  opens empty and stays inert: nothing seeds a candidate for a judge the host
  does not run.
  """

  require Logger
  require Ash.Query

  alias Harness.Promotion.Candidate
  alias Harness.Promotion.JudgeDecoder
  alias Harness.Promotion.Slot

  @slot_key "mission.judge.admission"

  @title "Mission judge admission"
  @contract %{
    "input" => %{
      "criterion_id" => "string",
      "criterion" => "map",
      "kind" => "string",
      "run_id" => "string",
      "evidence" => "map"
    },
    "output" => "map",
    "question" => nil
  }
  @residual_route %{"kind" => "question", "target" => "Harness.Mission.Judge"}
  @journal %{"record" => true, "sample" => 1.0, "max_rows" => 50_000}

  @doc "The slot key this seed opens."
  @spec slot_key() :: String.t()
  def slot_key, do: @slot_key

  @doc """
  Ensures the slot exists and, when the judge is configured, that it has its
  initial resident. Idempotent; every failure is logged and swallowed — a seed
  problem never stops the harness, and the next boot tries again.
  """
  @spec ensure() :: :ok | {:error, term()}
  def ensure do
    case ensure_slot() |> ensure_judge() do
      {:ok, _slot} -> :ok
      other -> other
    end
  end

  defp ensure_slot do
    case slot() do
      {:ok, nil} ->
        case Ash.create(Slot, slot_attrs(), action: :open, authorize?: false) do
          {:ok, slot} ->
            Logger.info("promotion slot #{@slot_key} opened")
            {:ok, slot}

          # Lost a race with another boot: the slot is there now.
          {:error, _} ->
            slot()
        end

      other ->
        other
    end
  end

  defp slot do
    Slot
    |> Ash.Query.filter(key == ^@slot_key)
    |> Ash.read_one(authorize?: false)
  end

  defp ensure_judge({:error, reason}), do: {:error, reason}

  defp ensure_judge({:ok, %Slot{} = slot}) do
    case slot.current_candidate_id do
      nil ->
        with {:ok, artifact} <- JudgeDecoder.artifact(),
             {:ok, candidate} <-
               Ash.create(
                 Candidate,
                 %{
                   slot_id: slot.id,
                   kind: :model,
                   artifact: artifact,
                   claim: :equivalent,
                   decoder: JudgeDecoder,
                   proposal: %{
                     "resource" => "Harness.Promotion.Seed",
                     "id" => @slot_key,
                     "digest" => artifact["content_hash"]
                   },
                   needs: [:llm]
                 },
                 action: :propose,
                 authorize?: false
               ),
             {:ok, slot} <-
               Ash.update(
                 slot,
                 %{candidate_id: candidate.id},
                 action: :admit_seed_resident,
                 authorize?: false
               ) do
          Logger.info("promotion slot #{@slot_key} admits the judge as its resident")
          {:ok, slot}
        else
          # The judge is off (no candidate), or the admit lost its one chance —
          # both leave the slot as it is, logged.
          {:error, :judge_off} -> {:ok, slot}
          {:error, reason} -> {:error, reason}
        end

      _resident ->
        {:ok, slot}
    end
  end

  defp slot_attrs do
    %{
      key: @slot_key,
      title: @title,
      contract: @contract,
      residual_route: @residual_route,
      journal: @journal
    }
  end
end
