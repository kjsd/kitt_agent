defmodule KittAgent.Memories do
  import Ecto.Query, warn: false

  alias KittAgent.ContextCache
  alias KittAgent.Datasets.{Kitt, Memory}
  alias KittAgent.Memories.Recall
  alias KittAgent.Repo
  alias KittAgent.Requests.Embeddings

  use BasicContexts,
    repo: Repo,
    funcs: [:get],
    attrs: [singular: :memory, plural: :memories, schema: Memory]

  @doc """
  Creates a private memory for `kitt` (when `%Kitt{}` or `kitt_id` binary is given)
  or a Shared World memory (when `nil` or `:world` is given), and asynchronously
  generates its vector embedding when enabled.
  """
  def create_memory(%Kitt{id: kitt_id}, content) when is_binary(content) do
    create_memory(kitt_id, %{content: content})
  end

  def create_memory(%Kitt{id: kitt_id}, attrs) when is_map(attrs) do
    create_memory(kitt_id, attrs)
  end

  def create_memory(:world, attrs) when is_map(attrs) do
    create_memory(nil, attrs)
  end

  def create_memory(kitt_id, attrs)
      when (is_binary(kitt_id) or is_nil(kitt_id)) and is_map(attrs) do
    normalized =
      attrs
      |> stringify_or_atomize_kitt_id(kitt_id)

    case %Memory{} |> Memory.changeset(normalized) |> Repo.insert() do
      {:ok, memory} ->
        maybe_embed_async(memory)
        invalidate_caches_for(memory.kitt_id)
        {:ok, memory}

      error ->
        error
    end
  end

  def update_memory(%Memory{} = memory, attrs) when is_map(attrs) do
    content_changed? =
      (Map.has_key?(attrs, :content) and attrs[:content] != memory.content) or
        (Map.has_key?(attrs, "content") and attrs["content"] != memory.content)

    case memory |> Memory.changeset(attrs) |> Repo.update() do
      {:ok, updated} ->
        if content_changed?, do: maybe_embed_async(updated)
        invalidate_caches_for(updated.kitt_id)
        {:ok, updated}

      error ->
        error
    end
  end

  def delete_memory(%Memory{} = memory) do
    case Repo.delete(memory) do
      {:ok, deleted} ->
        invalidate_caches_for(deleted.kitt_id)
        {:ok, deleted}

      error ->
        error
    end
  end

  def change_memory(%Memory{} = memory, attrs \\ %{}) do
    Memory.changeset(memory, attrs)
  end

  @doc """
  Supersedes an outdated situational memory with `new_attrs`, preserving historical lineage.
  Refuses to supersede locked (`core`) or Shared World (`kitt_id == nil`) memories.
  """
  def supersede_memory(%Memory{is_locked: true}, _new_attrs) do
    {:error, :cannot_supersede_core_memory}
  end

  def supersede_memory(%Memory{memory_tier: "core"}, _new_attrs) do
    {:error, :cannot_supersede_core_memory}
  end

  def supersede_memory(%Memory{kitt_id: nil}, _new_attrs) do
    {:error, :cannot_supersede_world_memory}
  end

  def supersede_memory(%Memory{} = old_memory, new_attrs) when is_map(new_attrs) do
    attrs_with_owner = stringify_or_atomize_kitt_id(new_attrs, old_memory.kitt_id)

    tx =
      Repo.transaction(fn ->
        case %Memory{} |> Memory.changeset(attrs_with_owner) |> Repo.insert() do
          {:ok, new_mem} ->
            case old_memory
                 |> Memory.changeset(%{superseded_by_id: new_mem.id})
                 |> Repo.update() do
              {:ok, _} -> new_mem
              {:error, cs} -> Repo.rollback(cs)
            end

          {:error, cs} ->
            Repo.rollback(cs)
        end
      end)

    case tx do
      {:ok, new_mem} ->
        maybe_embed_async(new_mem)
        invalidate_caches_for(new_mem.kitt_id)
        {:ok, new_mem}

      {:error, _} = err ->
        err
    end
  end

  @doc """
  Returns active locked Core memories for Shared World (`kitt_id == nil`) or a specific `kitt_id`.
  """
  def list_world_core_memories do
    Repo.all(
      from m in Memory,
        where: is_nil(m.kitt_id) and m.is_locked == true and is_nil(m.superseded_by_id),
        order_by: [desc: m.importance, asc: m.inserted_at, asc: m.id]
    )
  end

  def list_kitt_core_memories(kitt_id) when is_binary(kitt_id) and kitt_id != "" do
    Repo.all(
      from m in Memory,
        where: m.kitt_id == ^kitt_id and m.is_locked == true and is_nil(m.superseded_by_id),
        order_by: [desc: m.importance, asc: m.inserted_at, asc: m.id]
    )
  end

  def list_kitt_core_memories(_), do: []

  @doc """
  Fetches or upserts the persisted `Working Mind` record (`memory_tier == "working"`) for `kitt_id`.
  """
  def get_working_memory(kitt_id) when is_binary(kitt_id) and kitt_id != "" do
    Repo.one(
      from m in Memory,
        where:
          m.kitt_id == ^kitt_id and
            m.memory_tier == "working" and
            is_nil(m.superseded_by_id),
        order_by: [desc: m.updated_at, desc: m.id],
        limit: 1
    )
  end

  def get_working_memory(_), do: nil

  def upsert_working_memory(kitt_id, rolling_digest, active_threads, extra_meta \\ %{})
      when is_binary(kitt_id) and kitt_id != "" and is_binary(rolling_digest) and
             is_list(active_threads) do
    clean_threads =
      active_threads
      |> Enum.map(&to_string/1)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.take(5)

    meta =
      extra_meta
      |> Map.merge(%{
        "rolling_digest" => String.trim(rolling_digest),
        "active_threads" => clean_threads
      })

    body =
      [
        if(String.trim(rolling_digest) != "",
          do: "【直近の流れ】#{String.trim(rolling_digest)}",
          else: nil
        ),
        if(clean_threads != [], do: "【進行中の付箋】" <> Enum.join(clean_threads, " / "), else: nil)
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.join("\n")

    body = if body == "", do: "（待機中）", else: body

    attrs = %{
      kitt_id: kitt_id,
      content: body,
      memory_tier: "working",
      temporal_scope: "situational",
      importance: 3,
      is_locked: false,
      source: "hippocampus",
      metadata: meta
    }

    case get_working_memory(kitt_id) do
      nil -> %Memory{} |> Memory.changeset(attrs) |> Repo.insert()
      %Memory{} = existing -> existing |> Memory.changeset(attrs) |> Repo.update()
    end
  end

  @doc """
  Paginated query for `/kitt-web/memories` supporting `"world"` scope or a specific `kitt_id`.
  """
  def list_memories_paginated(params \\ %{}) do
    page = parse_pos_int(params["page"] || 1, 1)
    per_page = parse_pos_int(params["per_page"] || 10, 10)
    scope = params["scope"] || "world"
    tier_filter = params["memory_tier"] || ""
    show_archived? = params["show_archived"] in ["true", true]

    query = from m in Memory, order_by: [desc: m.inserted_at, desc: m.id]

    query =
      case scope do
        "world" ->
          from m in query, where: is_nil(m.kitt_id)

        kitt_id when is_binary(kitt_id) and kitt_id != "" ->
          from m in query, where: m.kitt_id == ^kitt_id

        _ ->
          from m in query, where: is_nil(m.kitt_id)
      end

    query =
      if show_archived? do
        query
      else
        from m in query, where: is_nil(m.superseded_by_id)
      end

    query =
      case tier_filter do
        t when is_binary(t) and t != "" -> from m in query, where: m.memory_tier == ^t
        _ -> from m in query, where: m.memory_tier != "working"
      end

    query =
      if params["is_locked"] in ["true", true] do
        from m in query, where: m.is_locked == true
      else
        query
      end

    total_entries = Repo.aggregate(query, :count, :id)
    total_pages = max(1, ceil(total_entries / per_page))
    page = min(page, total_pages)
    offset = (page - 1) * per_page

    entries =
      query
      |> limit(^per_page)
      |> offset(^offset)
      |> Repo.all()

    %{
      entries: entries,
      page_number: page,
      page_size: per_page,
      total_entries: total_entries,
      total_pages: total_pages
    }
  end

  def search_recall(kitt_or_id, query_text, opts \\ []) do
    Recall.search(kitt_or_id, query_text, opts)
  end

  # --- Legacy Compatibility Helpers ---

  def last_memory(%Kitt{id: id}) when is_binary(id) do
    Repo.one(
      from m in Memory,
        where: m.kitt_id == ^id and is_nil(m.superseded_by_id) and m.memory_tier != "working",
        order_by: [desc: m.inserted_at, desc: m.id],
        limit: 1
    )
  end

  def last_memory(_), do: nil

  def last_content(%Kitt{} = kitt) do
    kitt
    |> last_memory()
    |> then(&if(is_nil(&1), do: "", else: &1.content))
  end

  # --- Private Helpers ---

  defp stringify_or_atomize_kitt_id(attrs, kitt_id) do
    if Enum.any?(Map.keys(attrs), &is_binary/1) do
      Map.put(Map.new(attrs, fn {k, v} -> {to_string(k), v} end), "kitt_id", kitt_id)
    else
      Map.put(attrs, :kitt_id, kitt_id)
    end
  end

  defp maybe_embed_async(%Memory{memory_tier: "working"}), do: :ok

  defp maybe_embed_async(%Memory{} = memory) do
    if is_nil(memory.embedding) and is_binary(memory.content) and memory.content != "" and
         Embeddings.embeddings_enabled?() do
      Task.start(fn ->
        embed_input =
          if is_binary(memory.subject_name) and memory.subject_name != "" do
            "#{memory.subject_name}: #{memory.content}"
          else
            memory.content
          end

        case Embeddings.embed_text(embed_input) do
          {:ok, vec} ->
            case Repo.get(Memory, memory.id) do
              nil ->
                :ok

              live ->
                live
                |> Memory.changeset(%{embedding: Pgvector.new(vec)})
                |> Repo.update()
            end

          _ ->
            :ok
        end
      end)
    end
  end

  defp invalidate_caches_for(nil), do: ContextCache.invalidate_world_memories()
  defp invalidate_caches_for(kitt_id), do: ContextCache.invalidate_memory(kitt_id)

  defp parse_pos_int(i, _default) when is_integer(i) and i > 0, do: i

  defp parse_pos_int(s, default) when is_binary(s) do
    case Integer.parse(s) do
      {i, _} when i > 0 -> i
      _ -> default
    end
  end

  defp parse_pos_int(_, default), do: default
end
