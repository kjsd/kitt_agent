defmodule KittAgent.Repo.Migrations.SpeakerProfiles do
  use Ecto.Migration

  def up do
    execute "CREATE EXTENSION IF NOT EXISTS vector"

    create table(:speaker_profiles) do
      add :name, :string, null: false
      add :voiceprint, :vector, size: 256
      add :pitch_hz_mean, :float
      add :pitch_hz_std, :float
      add :speech_rate_cps, :float
      add :style_markers, {:array, :string}, default: [], null: false
      add :sample_count, :integer, default: 0, null: false
      add :is_locked, :boolean, default: false, null: false
      add :notes, :text
      add :last_seen_at, :utc_datetime

      timestamps(type: :utc_datetime)
    end

    execute """
    CREATE UNIQUE INDEX speaker_profiles_name_lower_uidx
    ON speaker_profiles (lower(name))
    """

    execute """
    CREATE INDEX speaker_profiles_voiceprint_hnsw_idx
    ON speaker_profiles USING hnsw (voiceprint vector_cosine_ops)
    WITH (m = 16, ef_construction = 64)
    """
  end

  def down do
    drop table(:speaker_profiles)
  end
end
