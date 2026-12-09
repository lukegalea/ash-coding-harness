defmodule Harness.Repo.Migrations.MemoryRecordsEmbeddingIndex do
  @moduledoc """
  The explicit ANN index over the memory embeddings .

  `Harness.Memory.Search`'s vector leg orders by pgvector `embedding <=>
  $1` (cosine); on a small corpus that is a sequential scan, and hnsw bounds
  it as the corpus grows. The embedding model identity is enforced per
  record (`model_identity` + the embedder's mixed-identity guard) — a
  re-embed under a new identity rebuilds this index along with the table.
  """
  use Ecto.Migration

  def up do
    execute(
      "CREATE INDEX IF NOT EXISTS memory_records_embedding_hnsw ON memory_records USING hnsw (embedding vector_cosine_ops)"
    )
  end

  def down do
    execute("DROP INDEX IF EXISTS memory_records_embedding_hnsw")
  end
end
