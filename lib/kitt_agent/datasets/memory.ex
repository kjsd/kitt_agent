defmodule KittAgent.Datasets.Memory do
  use Ecto.Schema
  import Ecto.Changeset

  @valid_tiers ~w(core working social skill episodic semantic)
  @valid_scopes ~w(timeless situational)
  @valid_subject_types ~w(human kitt skill environment)

  @derive {Jason.Encoder,
           only: [
             :id,
             :kitt_id,
             :content,
             :memory_tier,
             :subject_name,
             :subject_type,
             :subject_kitt_id,
             :temporal_scope,
             :importance,
             :is_locked,
             :source,
             :metadata
           ]}
  schema "memories" do
    field :content, :string
    field :embedding, Pgvector.Ecto.Vector
    field :memory_tier, :string, default: "episodic"
    field :subject_name, :string
    field :subject_type, :string
    field :temporal_scope, :string, default: "timeless"
    field :importance, :integer, default: 3
    field :is_locked, :boolean, default: false
    field :source, :string, default: "hippocampus"
    field :metadata, :map, default: %{}
    field :recall_count, :integer, default: 0
    field :last_recalled_at, :utc_datetime

    belongs_to :kitt, KittAgent.Datasets.Kitt, type: :binary_id
    belongs_to :subject_kitt, KittAgent.Datasets.Kitt, type: :binary_id
    belongs_to :superseded_by, __MODULE__

    timestamps()
  end

  def valid_tiers, do: @valid_tiers
  def valid_scopes, do: @valid_scopes
  def valid_subject_types, do: @valid_subject_types

  @doc false
  def changeset(memory, attrs) do
    memory
    |> cast(attrs, [
      :kitt_id,
      :content,
      :embedding,
      :memory_tier,
      :subject_name,
      :subject_type,
      :subject_kitt_id,
      :temporal_scope,
      :importance,
      :is_locked,
      :source,
      :metadata,
      :recall_count,
      :last_recalled_at,
      :superseded_by_id
    ])
    |> validate_required([:content])
    |> normalize_cognitive_fields(attrs)
    |> validate_inclusion(:memory_tier, @valid_tiers)
    |> validate_inclusion(:temporal_scope, @valid_scopes)
    |> validate_number(:importance, greater_than_or_equal_to: 1, less_than_or_equal_to: 5)
  end

  defp normalize_cognitive_fields(changeset, attrs) do
    explicit_unlock? = get_change(changeset, :is_locked) == false
    explicit_importance? = Map.has_key?(attrs, :importance) or Map.has_key?(attrs, "importance")
    new_record? = is_nil(changeset.data.id)

    changeset =
      case get_change(changeset, :subject_name) do
        str when is_binary(str) ->
          trimmed = String.trim(str)
          put_change(changeset, :subject_name, if(trimmed == "", do: nil, else: trimmed))

        _ ->
          changeset
      end

    changeset =
      case get_field(changeset, :subject_type) do
        t when t in @valid_subject_types -> changeset
        "" -> put_change(changeset, :subject_type, nil)
        nil -> changeset
        _ -> put_change(changeset, :subject_type, nil)
      end

    cond do
      explicit_unlock? and not new_record? ->
        if get_field(changeset, :memory_tier) == "core" do
          put_change(changeset, :memory_tier, "semantic")
        else
          changeset
        end

      get_change(changeset, :memory_tier) == "core" ->
        changeset
        |> put_change(:is_locked, true)
        |> maybe_default_importance(explicit_importance?, 5)

      get_field(changeset, :is_locked) == true ->
        changeset
        |> put_change(:memory_tier, "core")
        |> maybe_default_importance(explicit_importance?, 5)

      true ->
        changeset
    end
  end

  defp maybe_default_importance(changeset, true, _val), do: changeset

  defp maybe_default_importance(changeset, false, val),
    do: put_change(changeset, :importance, val)
end
