defmodule KittAgent.Datasets.SpeakerProfile do
  @moduledoc """
  Cross-Kitt biometric & acoustic speaker profile (`speaker_profiles` table).

  Separates physical speaker identification ("whose voice is speaking right now?")
  from per-Kitt subjective social memories (`memories` where `memory_tier == "social"`).
  """
  use Ecto.Schema
  import Ecto.Changeset

  @voiceprint_dimensions 256

  schema "speaker_profiles" do
    field :name, :string
    field :voiceprint, Pgvector.Ecto.Vector
    field :pitch_hz_mean, :float
    field :pitch_hz_std, :float
    field :speech_rate_cps, :float
    field :style_markers, {:array, :string}, default: []
    field :sample_count, :integer, default: 0
    field :is_locked, :boolean, default: false
    field :notes, :string
    field :last_seen_at, :utc_datetime

    timestamps(type: :utc_datetime)
  end

  def voiceprint_dimensions, do: @voiceprint_dimensions

  def changeset(profile, attrs) do
    profile
    |> cast(attrs, [
      :name,
      :voiceprint,
      :pitch_hz_mean,
      :pitch_hz_std,
      :speech_rate_cps,
      :style_markers,
      :sample_count,
      :is_locked,
      :notes,
      :last_seen_at
    ])
    |> update_change(:name, fn
      s when is_binary(s) -> String.trim(s)
      other -> other
    end)
    |> validate_required([:name])
    |> validate_length(:name, min: 1, max: 64)
    |> validate_number(:sample_count, greater_than_or_equal_to: 0)
    |> unique_constraint(:name, name: :speaker_profiles_name_lower_uidx)
  end
end
