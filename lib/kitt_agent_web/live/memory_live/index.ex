defmodule KittAgentWeb.MemoryLive.Index do
  use KittAgentWeb, :live_view

  alias KittAgent.Datasets.Memory
  alias KittAgent.{Kitts, Memories, MemoryMind}

  @impl true
  def mount(_params, _session, socket) do
    kitts = Kitts.all_kitts()

    {:ok,
     socket
     |> assign(:page_title, "Memories")
     |> assign(:kitts, kitts)
     |> assign(:editing_memory, nil)
     |> assign(:editing_code_hint, "")
     |> assign(:form, nil)}
  end

  @impl true
  def handle_params(params, _url, socket) do
    kitts = socket.assigns.kitts
    default_scope = if params["scope"], do: params["scope"], else: "world"
    selected_kitt = Enum.find(kitts, &(&1.id == default_scope))
    effective_scope = if selected_kitt, do: selected_kitt.id, else: "world"

    page_result =
      Memories.list_memories_paginated(Map.put(params, "scope", effective_scope))

    working_mind_rec =
      if selected_kitt, do: Memories.get_working_memory(selected_kitt.id), else: nil

    sensory_state =
      if selected_kitt, do: MemoryMind.get_sensory_state(selected_kitt.id), else: nil

    {:noreply,
     socket
     |> assign(:scope, effective_scope)
     |> assign(:selected_kitt, selected_kitt)
     |> assign(:working_mind_record, working_mind_rec)
     |> assign(:sensory_state, sensory_state)
     |> assign(:memories, page_result.entries)
     |> assign(:total_entries, page_result.total_entries)
     |> assign(:page_number, page_result.page_number)
     |> assign(:total_pages, page_result.total_pages)
     |> assign(:filter_tier, params["memory_tier"] || "")
     |> assign(:filter_is_locked, params["is_locked"] == "true")
     |> assign(:filter_show_archived, params["show_archived"] == "true")}
  end

  @impl true
  def handle_event("select_scope", %{"scope" => scope}, socket) do
    {:noreply, push_patch(socket, to: ~p"/kitt-web/memories?#{%{scope: scope}}")}
  end

  @impl true
  def handle_event("filter_change", params, socket) do
    query =
      %{
        scope: socket.assigns.scope,
        memory_tier: params["memory_tier"] || "",
        is_locked: params["is_locked"] || "",
        show_archived: params["show_archived"] || "",
        page: 1
      }
      |> Enum.reject(fn {_k, v} -> v in ["", false, nil] end)
      |> Map.new()

    {:noreply, push_patch(socket, to: ~p"/kitt-web/memories?#{query}")}
  end

  @impl true
  def handle_event("new_memory", _, socket) do
    default_tier = if socket.assigns.scope == "world", do: "semantic", else: "episodic"

    mem = %Memory{
      kitt_id: if(socket.assigns.scope == "world", do: nil, else: socket.assigns.scope),
      memory_tier: default_tier,
      temporal_scope: "timeless",
      importance: 3,
      is_locked: socket.assigns.scope == "world",
      source: if(socket.assigns.scope == "world", do: "world_admin", else: "user"),
      metadata: %{}
    }

    {:noreply,
     socket
     |> assign(:editing_memory, mem)
     |> assign(:editing_code_hint, "")
     |> assign(:form, to_form(Memories.change_memory(mem)))}
  end

  @impl true
  def handle_event("edit", %{"id" => id}, socket) do
    mem = Memories.get_memory!(id)
    code_hint = (mem.metadata && mem.metadata["code_hint"]) || ""

    {:noreply,
     socket
     |> assign(:editing_memory, mem)
     |> assign(:editing_code_hint, code_hint)
     |> assign(:form, to_form(Memories.change_memory(mem)))}
  end

  @impl true
  def handle_event("cancel_edit", _, socket) do
    {:noreply,
     socket
     |> assign(:editing_memory, nil)
     |> assign(:editing_code_hint, "")
     |> assign(:form, nil)}
  end

  @impl true
  def handle_event("validate", %{"memory" => mem_params}, socket) do
    code_hint = mem_params["code_hint"] || ""

    changeset =
      socket.assigns.editing_memory
      |> Memories.change_memory(mem_params)
      |> Map.put(:action, :validate)

    {:noreply,
     socket
     |> assign(:editing_code_hint, code_hint)
     |> assign(:form, to_form(changeset))}
  end

  @impl true
  def handle_event("save", %{"memory" => mem_params}, socket) do
    code_hint = String.trim(mem_params["code_hint"] || "")

    current_meta =
      (socket.assigns.editing_memory && socket.assigns.editing_memory.metadata) || %{}

    updated_meta =
      if code_hint == "" do
        Map.delete(current_meta, "code_hint")
      else
        Map.put(current_meta, "code_hint", code_hint)
      end

    owner_kitt_id = if socket.assigns.scope == "world", do: nil, else: socket.assigns.scope

    attrs =
      mem_params
      |> Map.delete("code_hint")
      |> Map.put("metadata", updated_meta)
      |> Map.put_new(
        "source",
        if(is_nil(owner_kitt_id), do: "world_admin", else: "user")
      )

    res =
      if socket.assigns.editing_memory.id do
        Memories.update_memory(socket.assigns.editing_memory, attrs)
      else
        Memories.create_memory(owner_kitt_id, attrs)
      end

    case res do
      {:ok, _} ->
        msg =
          if socket.assigns.editing_memory.id,
            do: "Memory updated successfully",
            else: "Memory created successfully"

        {:noreply,
         socket
         |> put_flash(:info, msg)
         |> assign(:editing_memory, nil)
         |> assign(:editing_code_hint, "")
         |> assign(:form, nil)
         |> reload_current_list()}

      {:error, %Ecto.Changeset{} = cs} ->
        {:noreply, assign(socket, :form, to_form(cs))}
    end
  end

  @impl true
  def handle_event("delete", %{"id" => id}, socket) do
    mem = Memories.get_memory!(id)
    {:ok, _} = Memories.delete_memory(mem)
    {:noreply, socket |> put_flash(:info, "Memory deleted") |> reload_current_list()}
  end

  defp reload_current_list(socket) do
    params = %{
      "page" => socket.assigns.page_number,
      "scope" => socket.assigns.scope,
      "memory_tier" => socket.assigns.filter_tier,
      "is_locked" => socket.assigns.filter_is_locked,
      "show_archived" => socket.assigns.filter_show_archived
    }

    page_result = Memories.list_memories_paginated(params)

    wm =
      if socket.assigns.selected_kitt,
        do: Memories.get_working_memory(socket.assigns.selected_kitt.id),
        else: nil

    sensory =
      if socket.assigns.selected_kitt,
        do: MemoryMind.get_sensory_state(socket.assigns.selected_kitt.id),
        else: nil

    socket
    |> assign(:working_mind_record, wm)
    |> assign(:sensory_state, sensory)
    |> assign(:memories, page_result.entries)
    |> assign(:total_entries, page_result.total_entries)
    |> assign(:page_number, page_result.page_number)
    |> assign(:total_pages, page_result.total_pages)
  end

  def pagination_params(target_page, scope, tier, is_locked, show_archived) do
    %{
      page: target_page,
      scope: scope,
      memory_tier: tier,
      is_locked: (is_locked && "true") || "",
      show_archived: (show_archived && "true") || ""
    }
    |> Enum.reject(fn {_k, v} -> v in ["", nil] end)
    |> Map.new()
  end
end
