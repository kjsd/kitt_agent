defmodule KittAgent.Datasets.Content do
  use Ecto.Schema
  import Ecto.Changeset

  use BasicContexts.Constants

  @derive {Jason.Encoder,
           only: [
             :id,
             :action,
             :parameter,
             :message,
             :listener,
             :speaker,
             :speaker_type,
             :speaker_kitt_id,
             :mood,
             :status,
             :timestamp,
             :audio_path
           ]}
  schema "contents" do
    field :action, :string
    field :parameter, :string
    field :message, :string
    field :listener, :string
    field :speaker, :string
    field :speaker_type, :string
    field :mood, :string
    field :status, :string
    field :audio_path, :string
    field :timestamp, :utc_datetime, virtual: true

    belongs_to :event, KittAgent.Datasets.Event
    belongs_to :speaker_kitt, KittAgent.Datasets.Kitt, type: :binary_id

    timestamps()
  end

  define(action_talk, "Talk")
  define(action_system, "SystemAction")

  define(status_pending, "pending")
  define(status_processing, "processing")
  define(status_completed, "completed")
  define(status_failed, "failed")

  @doc false
  def changeset(o, attrs) do
    o
    |> cast(attrs, [
      :action,
      :message,
      :parameter,
      :listener,
      :speaker,
      :speaker_type,
      :speaker_kitt_id,
      :mood,
      :status,
      :audio_path
    ])
    |> validate_required([:action, :message, :status])
  end
end
