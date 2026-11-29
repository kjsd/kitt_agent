defmodule KittAgent.MemoryMind do
  @moduledoc """
  Multi-Kitt Subconscious Associative Buffer, Working Mind, Embodied Sensory Slot,
  Active Speaker Hint Hook, and Per-Kitt Hippocampus Coordinator.

  Partitions lock-free ETS state (`:kitt_memory_mind`) by `kitt_id` so dozens of Kitts
  can coexist with zero idle overhead and 0ms WAN RAG latency on the voice critical path:

  - `{:working_mind, kitt_id}` — Rolling session digest + active threads for that Kitt.
  - `{:associative_buffer, kitt_id}` — Up to 4 memories pre-activated asynchronously after
    each turn from the 3-turn conversation trajectory (spanning private + Shared World memories).
  - `{:sensory_state, kitt_id}` — Volatile proprioceptive/embodied slot storing the latest
    `SystemAction` outcome (`completed` / `failed`) and mBot2 sensor `telemetry`.
  - `{:active_speaker, kitt_id}` — Hook for explicit speaker info or future Phase 2A voiceprint
    speaker identification (`%{name: ..., confidence: :high | :medium, source: ...}`).
  """

  use GenServer
  require Logger

  alias KittAgent.Datasets.{Content, Event, Kitt, Memory}
  alias KittAgent.{Events, Kitts, Memories}
  alias KittAgent.Memories.Recall

  @table :kitt_memory_mind

  @max_turn_memories 4
  @trajectory_event_window 6
  @trajectory_max_chars 500

  @hippocampus_quiet_debounce_ms 240_000
  @hippocampus_min_events 6
  @hippocampus_force_events 16
  @sensory_ttl_seconds 1_800
  @speaker_ttl_seconds 1_800

  # --- Client API ---

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Returns `%{rolling_digest: String.t(), active_threads: [String.t()]}` for `kitt_id` in ~0.02ms.
  Lazily hydrates from DB on first access for a Kitt when enabled.
  """
  def get_working_mind(kitt_or_id, opts \\ [])

  def get_working_mind(%Kitt{id: id}, opts), do: get_working_mind(id, opts)

  def get_working_mind(kitt_id, opts) when is_binary(kitt_id) and kitt_id != "" do
    default = %{rolling_digest: "", active_threads: []}

    if read_enabled?(opts) do
      table = ensure_table()

      case :ets.lookup(table, {:working_mind, kitt_id}) do
        [{{:working_mind, ^kitt_id}, val}] when is_map(val) ->
          val

        [] ->
          hydrated = hydrate_working_mind_from_db(kitt_id)
          :ets.insert(table, {{:working_mind, kitt_id}, hydrated})
          hydrated
      end
    else
      default
    end
  end

  def get_working_mind(_, _), do: %{rolling_digest: "", active_threads: []}

  @doc """
  Updates `Working Mind` in ETS for `kitt_id` (and optionally persists to Postgres).
  """
  def put_working_mind(kitt_or_id, rolling_digest, active_threads, opts \\ [])

  def put_working_mind(%Kitt{id: id}, digest, threads, opts),
    do: put_working_mind(id, digest, threads, opts)

  def put_working_mind(kitt_id, rolling_digest, active_threads, opts)
      when is_binary(kitt_id) and kitt_id != "" and is_binary(rolling_digest) and
             is_list(active_threads) do
    clean_digest = String.trim(rolling_digest)

    clean_threads =
      active_threads
      |> Enum.map(&to_string/1)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.take(5)

    entry = %{
      rolling_digest: clean_digest,
      active_threads: clean_threads,
      updated_at: DateTime.utc_now()
    }

    table = ensure_table()
    :ets.insert(table, {{:working_mind, kitt_id}, entry})

    if Keyword.get(opts, :persist, false) do
      Memories.upsert_working_memory(
        kitt_id,
        clean_digest,
        clean_threads,
        Keyword.get(opts, :metadata, %{})
      )
    end

    entry
  end

  @doc """
  Returns pre-warmed associative memories for `kitt_id` from ETS (~0.02ms).
  """
  def get_associative_buffer(kitt_or_id, opts \\ [])

  def get_associative_buffer(%Kitt{id: id}, opts), do: get_associative_buffer(id, opts)

  def get_associative_buffer(kitt_id, opts) when is_binary(kitt_id) and kitt_id != "" do
    if read_enabled?(opts) do
      table = ensure_table()

      case :ets.lookup(table, {:associative_buffer, kitt_id}) do
        [{{:associative_buffer, ^kitt_id}, %{memories: mems}}] when is_list(mems) -> mems
        _ -> []
      end
    else
      []
    end
  end

  def get_associative_buffer(_, _), do: []

  def put_associative_buffer(kitt_or_id, memories, trajectory_hash \\ nil)

  def put_associative_buffer(%Kitt{id: id}, memories, hash),
    do: put_associative_buffer(id, memories, hash)

  def put_associative_buffer(kitt_id, memories, trajectory_hash)
      when is_binary(kitt_id) and kitt_id != "" and is_list(memories) do
    table = ensure_table()

    :ets.insert(
      table,
      {{:associative_buffer, kitt_id},
       %{
         memories: Enum.take(memories, @max_turn_memories),
         trajectory_hash: trajectory_hash,
         updated_at: System.monotonic_time(:millisecond)
       }}
    )

    :ok
  end

  @doc """
  Zero-WAN-latency memory retrieval for `Prompts.make/2`.
  Merges ~1ms local Postgres actor/skill/proper-noun reflex hits with the warm `:associative_buffer`.
  """
  def get_recalled_memories_for_turn(kitt_or_id, last_user_text, opts \\ [])

  def get_recalled_memories_for_turn(%Kitt{id: id}, text, opts),
    do: get_recalled_memories_for_turn(id, text, opts)

  def get_recalled_memories_for_turn(kitt_id, last_user_text, opts)
      when is_binary(kitt_id) and kitt_id != "" do
    buffered = get_associative_buffer(kitt_id, opts)

    reflex =
      if read_enabled?(opts) and
           ((is_binary(last_user_text) and String.trim(last_user_text) != "") or
              not is_nil(opts[:speaker_name]) or not is_nil(opts[:speaker_kitt_id])) do
        try do
          Recall.fast_lexical_reflex(kitt_id, last_user_text || "",
            limit: 2,
            speaker_name: opts[:speaker_name],
            speaker_kitt_id: opts[:speaker_kitt_id]
          )
        rescue
          _ -> []
        end
      else
        []
      end

    (reflex ++ buffered)
    |> Enum.uniq_by(& &1.id)
    |> Enum.take(Keyword.get(opts, :limit, @max_turn_memories))
  end

  def get_recalled_memories_for_turn(_, _, _), do: []

  # --- Embodied Proprioception & Sensory Feedback Slot ---

  @doc """
  Updates volatile embodied/sensory telemetry for `kitt_id` in ETS (~0.01ms, zero DB writes).
  """
  def update_sensory_state(kitt_or_id, patch_map)

  def update_sensory_state(%Kitt{id: id}, patch), do: update_sensory_state(id, patch)

  def update_sensory_state(kitt_id, patch_map)
      when is_binary(kitt_id) and kitt_id != "" and is_map(patch_map) do
    table = ensure_table()
    now = DateTime.utc_now()

    existing =
      case :ets.lookup(table, {:sensory_state, kitt_id}) do
        [{{:sensory_state, ^kitt_id}, map}] when is_map(map) -> map
        _ -> %{last_action: nil, telemetry: %{}}
      end

    merged_telemetry =
      case Map.get(patch_map, :telemetry) || Map.get(patch_map, "telemetry") do
        t when is_map(t) -> Map.merge(existing[:telemetry] || %{}, t)
        _ -> existing[:telemetry] || %{}
      end

    last_action =
      Map.get(patch_map, :last_action) || Map.get(patch_map, "last_action") ||
        existing[:last_action]

    updated = %{
      updated_at: now,
      last_action: last_action,
      telemetry: merged_telemetry
    }

    :ets.insert(table, {{:sensory_state, kitt_id}, updated})
    updated
  end

  def update_sensory_state(_, _), do: :ok

  @doc """
  Records completion or failure of a physical mBot2 `SystemAction` (and optional sensor payload).
  """
  def record_action_outcome(kitt_id, content, status, extra_params \\ %{})

  def record_action_outcome(kitt_id, %Content{} = content, status, extra_params)
      when is_binary(kitt_id) and kitt_id != "" and status in ["completed", "failed"] do
    code_preview =
      (content.parameter || "")
      |> String.replace(~r/\s+/u, " ")
      |> String.slice(0, 120)

    detail = extra_params["detail"] || extra_params["error"] || extra_params[:detail]
    telemetry = extra_params["telemetry"] || extra_params[:telemetry]

    patch =
      %{
        last_action: %{
          content_id: content.id,
          status: status,
          code_summary: code_preview,
          detail: detail,
          at: DateTime.utc_now()
        }
      }
      |> then(fn m -> if is_map(telemetry), do: Map.put(m, :telemetry, telemetry), else: m end)

    update_sensory_state(kitt_id, patch)
  end

  def record_action_outcome(_, _, _, _), do: :ok

  @doc """
  Returns fresh embodied sensory state for `kitt_id`, or `nil` if empty/expired.
  """
  def get_sensory_state(kitt_or_id, now \\ DateTime.utc_now())

  def get_sensory_state(%Kitt{id: id}, now), do: get_sensory_state(id, now)

  def get_sensory_state(kitt_id, now) when is_binary(kitt_id) and kitt_id != "" do
    table = ensure_table()

    case :ets.lookup(table, {:sensory_state, kitt_id}) do
      [{{:sensory_state, ^kitt_id}, %{updated_at: %DateTime{} = ts} = state}] ->
        if DateTime.diff(now, ts, :second) <= @sensory_ttl_seconds and
             (not is_nil(state[:last_action]) or map_size(state[:telemetry] || %{}) > 0) do
          state
        else
          nil
        end

      _ ->
        nil
    end
  end

  def get_sensory_state(_, _), do: nil

  # --- Active Speaker Identification Hook (Phase 1 Plug for Phase 2A Voiceprints) ---

  @doc """
  Sets the currently identified/estimated speaker for `kitt_id`.
  `speaker_info` example: `%{name: "たろう", confidence: :high | :medium, source: :voiceprint | :explicit, kitt_id: nil}`.
  """
  def set_active_speaker(kitt_or_id, speaker_info)

  def set_active_speaker(%Kitt{id: id}, info), do: set_active_speaker(id, info)

  def set_active_speaker(kitt_id, %{name: name} = info)
      when is_binary(kitt_id) and kitt_id != "" and is_binary(name) do
    trimmed = String.trim(name)

    if trimmed == "" do
      :ok
    else
      table = ensure_table()

      entry = %{
        name: trimmed,
        confidence: Map.get(info, :confidence, :high),
        source: Map.get(info, :source, :explicit),
        kitt_id: Map.get(info, :kitt_id),
        updated_at: DateTime.utc_now()
      }

      :ets.insert(table, {{:active_speaker, kitt_id}, entry})
      entry
    end
  end

  def set_active_speaker(_, _), do: :ok

  def get_active_speaker(kitt_or_id, now \\ DateTime.utc_now())

  def get_active_speaker(%Kitt{id: id}, now), do: get_active_speaker(id, now)

  def get_active_speaker(kitt_id, now) when is_binary(kitt_id) and kitt_id != "" do
    table = ensure_table()

    case :ets.lookup(table, {:active_speaker, kitt_id}) do
      [{{:active_speaker, ^kitt_id}, %{updated_at: %DateTime{} = ts} = entry}] ->
        if DateTime.diff(now, ts, :second) <= @speaker_ttl_seconds, do: entry, else: nil

      _ ->
        nil
    end
  end

  def get_active_speaker(_, _), do: nil

  # --- Post-Turn Priming & Hippocampus Scheduling ---

  @doc """
  Called asynchronously after a conversational turn finishes for `kitt`.
  1. Warms `{:associative_buffer, kitt.id}` from the latest 3-turn trajectory.
  2. Arms/debounces the per-Kitt Hippocampus consolidation timer.
  """
  def notify_turn_completed_async(kitt, opts \\ [])

  def notify_turn_completed_async(%Kitt{id: kitt_id} = kitt, opts)
      when is_binary(kitt_id) do
    if enabled?(opts) do
      prime_after_turn_async(kitt, nil, opts)

      if pid = Process.whereis(__MODULE__) do
        GenServer.cast(pid, {:record_turn_activity, kitt_id, opts})
      end
    end

    :ok
  end

  def notify_turn_completed_async(_, _), do: :ok

  @doc """
  Primes `{:associative_buffer, kitt.id}` from recent events.
  """
  def prime_after_turn_async(%Kitt{id: kitt_id}, events \\ nil, opts \\ [])
      when is_binary(kitt_id) do
    if enabled?(opts) do
      runner = fn ->
        try do
          evs = events || Events.anchored_recents(%Kitt{id: kitt_id}, @trajectory_event_window, 4)
          {query, last_speaker, last_speaker_kitt_id} = build_trajectory_query_and_speaker(evs)
          hash = :erlang.phash2({query, last_speaker, last_speaker_kitt_id})
          table = ensure_table()

          already_primed? =
            case :ets.lookup(table, {:associative_buffer, kitt_id}) do
              [{{:associative_buffer, ^kitt_id}, %{trajectory_hash: ^hash}}] -> true
              _ -> false
            end

          if query != "" and not already_primed? do
            recalled =
              Recall.search(
                kitt_id,
                query,
                Keyword.merge(opts,
                  limit: @max_turn_memories,
                  speaker_name: last_speaker,
                  speaker_kitt_id: last_speaker_kitt_id
                )
              )

            put_associative_buffer(kitt_id, recalled, hash)
          end
        rescue
          e ->
            Logger.warning("⚠️ MemoryMind priming skipped for kitt=#{kitt_id}: #{inspect(e)}")
        end
      end

      if Keyword.get(opts, :sync, false) do
        runner.()
      else
        Task.start(runner)
      end
    end

    :ok
  end

  @doc """
  Builds a clean multi-turn conversational trajectory string and extracts the latest speaker metadata.
  """
  def build_trajectory_query_and_speaker(events) when is_list(events) do
    recent = Enum.take(events, -@trajectory_event_window)

    last_user_content =
      recent
      |> Enum.reverse()
      |> Enum.find_value(fn
        %Event{role: "user", content: %Content{} = c} -> c
        %Event{role: "user", content: c} when is_map(c) -> c
        _ -> nil
      end)

    speaker_name =
      case last_user_content do
        %{speaker: s} when is_binary(s) and s not in ["", "user"] -> s
        _ -> nil
      end

    speaker_kitt_id =
      case last_user_content do
        %{speaker_kitt_id: kid} when is_binary(kid) and kid != "" -> kid
        _ -> nil
      end

    query =
      recent
      |> Enum.map(fn
        %Event{content: %Content{message: msg, speaker: spk}} ->
          prefix = if is_binary(spk) and spk not in ["", "user"], do: "#{spk}: ", else: ""
          prefix <> clean_dialogue(msg)

        %Event{content: %{message: msg}} ->
          clean_dialogue(msg)

        _ ->
          ""
      end)
      |> Enum.reject(&(&1 == ""))
      |> Enum.join(" / ")
      |> String.slice(-@trajectory_max_chars, @trajectory_max_chars)

    {query, speaker_name, speaker_kitt_id}
  end

  def build_trajectory_query_and_speaker(_), do: {"", nil, nil}

  def clear_all do
    if :ets.whereis(@table) != :undefined do
      :ets.delete_all_objects(@table)
    end

    :ok
  end

  def read_enabled?(opts \\ []) do
    case Keyword.fetch(opts, :enabled) do
      {:ok, val} -> val == true
      :error -> Application.get_env(:kitt_agent, :memory_mind_enabled, true) == true
    end
  end

  def enabled?(opts \\ []) do
    case Keyword.fetch(opts, :enabled) do
      {:ok, val} ->
        val == true

      :error ->
        case Application.fetch_env(:kitt_agent, :memory_mind_enabled) do
          {:ok, val} ->
            val == true

          :error ->
            Application.get_env(:kitt_agent, KittAgent.Requests, [])
            |> Keyword.get(:talk, [])
            |> Keyword.get(:enable_summarizer, true)
        end
    end
  end

  # --- GenServer Callbacks (Per-Kitt Hippocampus Debounce Coordinator) ---

  @impl true
  def init(_opts) do
    ensure_table()
    {:ok, %{sessions: %{}}}
  end

  @impl true
  def handle_cast({:record_turn_activity, kitt_id, opts}, state) do
    sess =
      Map.get(state.sessions, kitt_id, %{
        pending_events: 0,
        last_consolidated_event_id: nil,
        timer_ref: nil,
        consolidating?: false
      })

    if sess.timer_ref, do: Process.cancel_timer(sess.timer_ref)
    new_pending = sess.pending_events + 2

    next_sess =
      if new_pending >= @hippocampus_force_events and not sess.consolidating? do
        spawn_hippocampus(kitt_id, %{sess | pending_events: new_pending, timer_ref: nil})
      else
        debounce_ms = Keyword.get(opts, :debounce_ms, @hippocampus_quiet_debounce_ms)
        ref = Process.send_after(self(), {:run_hippocampus, kitt_id}, debounce_ms)
        %{sess | pending_events: new_pending, timer_ref: ref}
      end

    {:noreply, put_in(state, [:sessions, kitt_id], next_sess)}
  end

  @impl true
  def handle_info({:run_hippocampus, kitt_id}, state) do
    case Map.get(state.sessions, kitt_id) do
      nil ->
        {:noreply, state}

      %{consolidating?: false, pending_events: count} = sess
      when count >= @hippocampus_min_events ->
        next_sess = spawn_hippocampus(kitt_id, %{sess | timer_ref: nil})
        {:noreply, put_in(state, [:sessions, kitt_id], next_sess)}

      sess ->
        {:noreply, put_in(state, [:sessions, kitt_id], %{sess | timer_ref: nil})}
    end
  end

  @impl true
  def handle_info({:hippocampus_done, kitt_id, new_last_event_id}, state) do
    case Map.get(state.sessions, kitt_id) do
      nil ->
        {:noreply, state}

      sess ->
        next_id = new_last_event_id || sess.last_consolidated_event_id

        next_sess = %{
          sess
          | consolidating?: false,
            pending_events: 0,
            last_consolidated_event_id: next_id
        }

        {:noreply, put_in(state, [:sessions, kitt_id], next_sess)}
    end
  end

  @impl true
  def handle_info(_msg, state), do: {:noreply, state}

  defp spawn_hippocampus(kitt_id, sess) do
    server = self()
    since_id = sess.last_consolidated_event_id

    if Code.ensure_loaded?(KittAgent.MemoryMind.Hippocampus) do
      Task.start(fn ->
        next_id =
          try do
            case Kitts.get_kitt(kitt_id) do
              %Kitt{} = kitt ->
                case apply(KittAgent.MemoryMind.Hippocampus, :consolidate_session, [
                       kitt,
                       [since_event_id: since_id]
                     ]) do
                  {:ok, %{last_event_id: id}} -> id
                  _ -> since_id
                end

              _ ->
                since_id
            end
          rescue
            e ->
              Logger.warning("⚠️ Hippocampus error for kitt=#{kitt_id}: #{inspect(e)}")
              since_id
          end

        send(server, {:hippocampus_done, kitt_id, next_id})
      end)

      %{sess | consolidating?: true}
    else
      %{sess | pending_events: 0}
    end
  end

  defp hydrate_working_mind_from_db(kitt_id) do
    try do
      case Memories.get_working_memory(kitt_id) do
        %Memory{metadata: meta} when is_map(meta) ->
          %{
            rolling_digest: meta["rolling_digest"] || "",
            active_threads: meta["active_threads"] || [],
            updated_at: DateTime.utc_now()
          }

        _ ->
          %{rolling_digest: "", active_threads: []}
      end
    rescue
      _ -> %{rolling_digest: "", active_threads: []}
    end
  end

  defp clean_dialogue(str) when is_binary(str) do
    str
    |> then(&Regex.replace(~r/\[[a-zA-Z_:]+\]/, &1, " "))
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
  end

  defp clean_dialogue(_), do: ""

  defp ensure_table do
    case :ets.whereis(@table) do
      :undefined ->
        try do
          :ets.new(@table, [
            :named_table,
            :public,
            :set,
            read_concurrency: true,
            write_concurrency: true
          ])
        rescue
          ArgumentError -> @table
        end

      _tid ->
        @table
    end
  end
end
