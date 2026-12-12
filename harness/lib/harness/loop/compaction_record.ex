defmodule Harness.Loop.CompactionRecord do
  @moduledoc """
  The host record behind context compaction: one append-only row per accepted
  summary (`docs/design/compaction-seam.md` decides the seam; the writer is
  `Harness.Loop.CompactionWriter`).

  The covered text is never lost with this table: the vendor journal keeps
  every covered message byte-exact, and the summary is only ever the model's
  view of it. `span_digest` is the row's identity — a projection verifies the
  covered block against it before anything is dropped, and a mismatch raises.

  Rows are append-only so a replayed step finds the summary that fits its own
  conversation length: `latest/2` answers the newest row whose boundary lies
  inside the messages handed to it.
  """

  use Ecto.Schema

  import Ecto.Query

  alias Harness.Repo

  @primary_key {:id, :binary_id, autogenerate: true}
  @timestamps_opts [type: :utc_datetime_usec]

  schema "harness_loop_compactions" do
    field(:run_id, :binary_id)
    field(:boundary, :integer)
    field(:covered, :integer)
    field(:watermark, :float)
    field(:span_digest, :string)
    field(:summary, :string)

    timestamps()
  end

  @doc """
  The newest summary whose covered block fits `length` messages: a replay at
  an earlier step answers the older row, deterministically.
  """
  @spec latest(term(), non_neg_integer()) :: %__MODULE__{} | nil
  def latest(run_id, length) do
    from(r in __MODULE__,
      where: r.run_id == ^run_id and r.boundary <= ^length and r.boundary - r.covered >= 0,
      order_by: [desc: r.inserted_at, desc: r.boundary],
      limit: 1
    )
    |> Repo.one()
  end

  @spec insert(String.t(), non_neg_integer(), non_neg_integer(), float(), String.t(), String.t()) ::
          {:ok, %__MODULE__{}} | {:error, term()}
  def insert(run_id, boundary, covered, watermark, span_digest, summary) do
    %__MODULE__{
      run_id: run_id,
      boundary: boundary,
      covered: covered,
      watermark: watermark,
      span_digest: span_digest,
      summary: summary
    }
    |> Repo.insert()
  end
end
