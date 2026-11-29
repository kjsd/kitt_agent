defmodule KittAgent.Repo.Migrations.CognitiveMemories do
  use Ecto.Migration

  def up do
    execute("CREATE EXTENSION IF NOT EXISTS vector")
    execute("CREATE EXTENSION IF NOT EXISTS pg_trgm")

    alter table("memories") do
      add :embedding, :vector, size: 1536
      add :memory_tier, :string, default: "episodic", null: false
      add :subject_name, :string
      add :subject_type, :string
      add :subject_kitt_id, references(:kitts, type: :binary_id, on_delete: :nilify_all)
      add :temporal_scope, :string, default: "timeless", null: false
      add :importance, :integer, default: 3, null: false
      add :is_locked, :boolean, default: false, null: false
      add :source, :string, default: "hippocampus", null: false
      add :metadata, :map, default: %{}, null: false
      add :recall_count, :integer, default: 0, null: false
      add :last_recalled_at, :utc_datetime
      add :superseded_by_id, references(:memories, on_delete: :nilify_all)
    end

    alter table("contents") do
      add :speaker, :string
      add :speaker_type, :string
      add :speaker_kitt_id, references(:kitts, type: :binary_id, on_delete: :nilify_all)
    end

    flush()

    # Preserve each Kitt's latest rolling summary as an active episodic memory
    # and mark older intermediate summary snapshots as superseded so nothing is lost or duplicated.
    execute("""
    UPDATE memories
    SET source = 'legacy_summary',
        memory_tier = 'episodic'
    """)

    execute("""
    WITH latest_per_kitt AS (
      SELECT kitt_id, MAX(id) AS max_id
      FROM memories
      WHERE kitt_id IS NOT NULL
      GROUP BY kitt_id
    )
    UPDATE memories m
    SET superseded_by_id = l.max_id
    FROM latest_per_kitt l
    WHERE m.kitt_id = l.kitt_id
      AND m.id < l.max_id
    """)

    execute("""
    CREATE INDEX memories_embedding_hnsw_idx
    ON memories
    USING hnsw (embedding vector_cosine_ops)
    WITH (m = 16, ef_construction = 64)
    """)

    execute("""
    CREATE INDEX memories_content_trgm_idx
    ON memories
    USING gin (content gin_trgm_ops)
    """)

    execute("""
    CREATE INDEX memories_subject_trgm_idx
    ON memories
    USING gin (subject_name gin_trgm_ops)
    """)

    execute("""
    CREATE INDEX memories_kitt_active_idx
    ON memories (kitt_id, memory_tier)
    WHERE superseded_by_id IS NULL
    """)

    create index(:memories, [:superseded_by_id])
    create index(:memories, [:subject_kitt_id])
    create index(:contents, [:speaker_kitt_id])
  end

  def down do
    drop_if_exists index(:contents, [:speaker_kitt_id])
    drop_if_exists index(:memories, [:subject_kitt_id])
    drop_if_exists index(:memories, [:superseded_by_id])
    execute("DROP INDEX IF EXISTS memories_kitt_active_idx")
    execute("DROP INDEX IF EXISTS memories_subject_trgm_idx")
    execute("DROP INDEX IF EXISTS memories_content_trgm_idx")
    execute("DROP INDEX IF EXISTS memories_embedding_hnsw_idx")

    alter table("contents") do
      remove :speaker_kitt_id
      remove :speaker_type
      remove :speaker
    end

    alter table("memories") do
      remove :superseded_by_id
      remove :last_recalled_at
      remove :recall_count
      remove :metadata
      remove :source
      remove :is_locked
      remove :importance
      remove :temporal_scope
      remove :subject_kitt_id
      remove :subject_type
      remove :subject_name
      remove :memory_tier
      remove :embedding
    end
  end
end
