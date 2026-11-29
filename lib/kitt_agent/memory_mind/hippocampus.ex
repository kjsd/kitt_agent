defmodule KittAgent.MemoryMind.Hippocampus do
  @moduledoc """
  Subjective, Social, and Embodied-Skill Memory Consolidation Worker ("海馬ワーカー").

  Runs per-Kitt during quiet periods (4-minute debounce after >= 6 events, or at 16 events):
  1. Writes `Working Mind` (`rolling_digest` + `active_threads`) and long-term memories in
     each Kitt's own `lang` and subjective character voice (`personality`).
  2. Extracts `social` memories for humans and fellow Kitts — including speaking style,
     first-person pronouns, how they address Kitt, and favorite requests.
  3. Extracts `skill` memories for named mBot2 moves or effective MicroPython/sensor patterns.
  4. Supersedes outdated `situational` memories while strictly protecting `core` (`is_locked`)
     and Shared World (`kitt_id == nil`) memories.
  """

  require Logger

  alias KittAgent.Datasets.{Content, Kitt, Memory}
  alias KittAgent.{Events, Memories, MemoryMind, Repo}
  alias KittAgent.Memories.Recall
  alias KittAgent.Requests.{OpenRouter, Prompts}

  @max_session_events 32
  @max_ops_per_pass 5

  @doc """
  Consolidates recent unconsolidated events for `kitt` into `Working Mind` and `memories`.
  """
  def consolidate_session(kitt, opts \\ [])

  def consolidate_session(%Kitt{id: kitt_id} = kitt, opts) when is_binary(kitt_id) do
    since_id = Keyword.get(opts, :since_event_id)
    min_events = Keyword.get(opts, :min_events, 2)

    events =
      Keyword.get_lazy(opts, :events, fn ->
        Events.list_since_id(kitt, since_id, @max_session_events)
      end)

    last_id =
      case List.last(events) do
        %{id: id} -> id
        _ -> since_id
      end

    if length(events) < min_events do
      {:ok, %{status: :noop, last_event_id: last_id, added: 0, superseded: 0}}
    else
      current_wm = MemoryMind.get_working_mind(kitt, enabled: true)

      {trajectory_query, last_speaker, last_spk_kitt_id} =
        MemoryMind.build_trajectory_query_and_speaker(events)

      existing_candidates =
        Keyword.get_lazy(opts, :existing_candidates, fn ->
          if trajectory_query == "" do
            []
          else
            Recall.search(kitt_id, trajectory_query,
              include_world: false,
              limit: 8,
              min_score: 0.30,
              speaker_name: last_speaker,
              speaker_kitt_id: last_spk_kitt_id,
              touch_recall: false
            )
          end
        end)

      sys_prompt = build_system_prompt(kitt)
      user_prompt = build_user_prompt(kitt, events, current_wm, existing_candidates)

      generator =
        Keyword.get(opts, :generator, fn sys, usr -> default_llm_call(kitt, sys, usr) end)

      case generator.(sys_prompt, user_prompt) do
        {:ok, raw_json} ->
          case parse_consolidation_json(raw_json) do
            {:ok, parsed} ->
              apply_consolidation(kitt, parsed, current_wm, existing_candidates, last_id)

            {:error, reason} ->
              Logger.warning(
                "⚠️ Hippocampus JSON parse skipped for #{kitt.name}: #{inspect(reason)}"
              )

              {:error, reason}
          end

        {:error, reason} ->
          Logger.warning("⚠️ Hippocampus LLM call failed for #{kitt.name}: #{inspect(reason)}")
          {:error, reason}
      end
    end
  end

  def consolidate_session(_, _), do: {:error, :invalid_kitt}

  @doc """
  Parses raw LLM JSON response (stripping optional markdown fences).
  """
  def parse_consolidation_json(raw_text) when is_binary(raw_text) do
    cleaned =
      raw_text
      |> String.trim()
      |> then(&Regex.replace(~r/\A```(?:json)?\s*/i, &1, ""))
      |> then(&Regex.replace(~r/\s*```\z/, &1, ""))
      |> extract_json_object()

    case Jason.decode(cleaned) do
      {:ok, map} when is_map(map) -> {:ok, map}
      {:ok, _} -> {:error, :not_json_object}
      {:error, err} -> {:error, err}
    end
  end

  def parse_consolidation_json(_), do: {:error, :invalid_input}

  # --- Prompt Construction ---

  defp build_system_prompt(%Kitt{name: name, lang: lang, biography: bio}) do
    personality =
      if bio && is_binary(bio.personality) do
        String.replace(bio.personality, "%%NAME%%", name)
      else
        ""
      end

    """
    You are the Hippocampus (cognitive memory organizer) for the AI robot "#{name}".
    Output STRICTLY a single valid JSON object (no markdown commentary).
    Write all memory text (`rolling_digest`, `active_threads`, `content`) in **#{lang || "Japanese"}**, colored naturally by "#{name}"'s own subjective viewpoint and personality:
    <personality>#{personality}</personality>

    Memory Tiers & Rules:
    1. `working_mind`:
       - `rolling_digest`: Concise 2-4 sentence summary of recent interactions from "#{name}"'s perspective.
       - `active_threads`: Up to 5 short bullet strings of ongoing topics, promises, or tasks.
    2. `memory_ops`:
       - If the conversation was trivial small talk with no lasting facts/skills/people, return `[]`.
       - `tier: "social"`: Memories about a specific person or fellow Kitt (`subject_name`: their name, `subject_type`: `"human"` or `"kitt"`). Include their speaking style, first-person pronouns, how they call "#{name}", and what they enjoy!
       - `tier: "skill"`: Named physical mBot2 moves, choreographies, or sensor tricks (`subject_name`: move/skill name, optional `"code_hint"` with concise MicroPython snippet).
       - `tier: "episodic"`: Memorable events experienced by "#{name}" (written subjectively).
       - `tier: "semantic"`: General facts, promises, or environment observations.
       - Use `{"op": "supersede", "old_id": <int>, ...}` when an existing candidate memory's situation or person/skill info has updated or evolved. Never duplicate an unchanged candidate.
    """
  end

  defp build_user_prompt(%Kitt{} = kitt, events, current_wm, candidates) do
    log_text =
      events
      |> Events.with_timestamp(kitt)
      |> Enum.map_join("\n", fn %{role: role, content: c} = ev ->
        ts = Map.get(ev, :timestamp) || Map.get(ev, :inserted_at)
        c_map = c || %Content{}
        msg = Map.get(c_map, :message) || ""
        action = Map.get(c_map, :action) || "Talk"
        param = Map.get(c_map, :parameter) || ""
        spk = Map.get(c_map, :speaker)

        actor =
          cond do
            role == "assistant" -> kitt.name
            is_binary(spk) and spk not in ["", "user"] -> spk
            true -> "User"
          end

        code_note =
          if action == "SystemAction" and param != "" do
            short_code = param |> String.replace(~r/\s+/u, " ") |> String.slice(0, 140)
            " [ActionCode: #{short_code}]"
          else
            ""
          end

        "[#{ts}] #{actor}: #{msg}#{code_note}"
      end)

    candidates_text =
      case candidates do
        [] ->
          "(None)"

        list ->
          Enum.map_join(list, "\n", fn m ->
            subj = if m.subject_name, do: " | subject=#{m.subject_name}", else: ""

            "- [ID: #{m.id} | tier=#{m.memory_tier} | scope=#{m.temporal_scope}#{subj}] #{m.content}"
          end)
      end

    threads_text =
      case current_wm.active_threads do
        list when is_list(list) and list != [] -> Enum.map_join(list, "\n", &"- #{&1}")
        _ -> "(None)"
      end

    """
    [Current Working Mind]
    rolling_digest: #{if (current_wm.rolling_digest || "") == "", do: "(Empty)", else: current_wm.rolling_digest}
    active_threads:
    #{threads_text}

    [Existing Private Memory Candidates (Eligible for `supersede`)]
    #{candidates_text}

    [New Conversation & Physical Action Log]
    #{log_text}

    [Output JSON Schema]
    {
      "rolling_digest": "...",
      "active_threads": ["..."],
      "memory_ops": [
        {
          "op": "add",
          "tier": "social | skill | episodic | semantic",
          "subject_name": "person/kitt/skill name or null",
          "subject_type": "human | kitt | skill | environment | null",
          "scope": "timeless | situational",
          "importance": 1..5,
          "code_hint": "optional concise MicroPython snippet for skill tier or null",
          "content": "..."
        },
        {
          "op": "supersede",
          "old_id": 123,
          "tier": "social | skill | episodic | semantic",
          "subject_name": "optional",
          "subject_type": "optional",
          "scope": "situational | timeless",
          "importance": 1..5,
          "code_hint": "optional",
          "content": "..."
        }
      ]
    }
    """
  end

  # --- Result Application & Sanctuary Guards ---

  defp apply_consolidation(%Kitt{id: kitt_id} = kitt, parsed, current_wm, candidates, last_id) do
    new_digest =
      case parsed["rolling_digest"] do
        s when is_binary(s) and s != "" -> s
        _ -> current_wm.rolling_digest || ""
      end

    new_threads =
      case parsed["active_threads"] do
        list when is_list(list) -> list
        _ -> current_wm.active_threads || []
      end

    MemoryMind.put_working_mind(kitt, new_digest, new_threads, persist: true)

    candidate_map =
      candidates
      |> Enum.filter(fn m ->
        m.kitt_id == kitt_id and not m.is_locked and m.memory_tier != "core"
      end)
      |> Map.new(&{&1.id, &1})

    ops =
      case parsed["memory_ops"] do
        list when is_list(list) -> Enum.take(list, @max_ops_per_pass)
        _ -> []
      end

    {added, superseded} =
      Enum.reduce(ops, {0, 0}, fn op_map, {add_acc, sup_acc} ->
        case execute_op(kitt_id, op_map, candidate_map) do
          :added -> {add_acc + 1, sup_acc}
          :superseded -> {add_acc, sup_acc + 1}
          _ -> {add_acc, sup_acc}
        end
      end)

    Logger.info(
      "🧠 Hippocampus [#{kitt.name}] consolidated up to event ##{inspect(last_id)} (added=#{added}, superseded=#{superseded})"
    )

    {:ok,
     %{
       status: :consolidated,
       last_event_id: last_id,
       added: added,
       superseded: superseded
     }}
  end

  defp execute_op(kitt_id, %{"op" => "add", "content" => content} = op, candidate_map)
       when is_binary(content) do
    trimmed = String.trim(content)

    duplicate? =
      trimmed == "" or
        Enum.any?(Map.values(candidate_map), fn m ->
          String.trim(m.content || "") == trimmed
        end)

    if duplicate? do
      :noop
    else
      attrs = build_memory_attrs(op, trimmed, nil)

      case Memories.create_memory(kitt_id, attrs) do
        {:ok, _} -> :added
        _ -> :noop
      end
    end
  end

  defp execute_op(
         kitt_id,
         %{"op" => "supersede", "old_id" => old_id, "content" => content} = op,
         candidate_map
       )
       when is_integer(old_id) and is_binary(content) do
    trimmed = String.trim(content)

    old_mem =
      Map.get(candidate_map, old_id) ||
        fetch_private_mutable_memory(kitt_id, old_id)

    case {trimmed != "", old_mem} do
      {true, %Memory{kitt_id: ^kitt_id, is_locked: false, memory_tier: tier} = target}
      when tier != "core" ->
        attrs = build_memory_attrs(op, trimmed, target)

        case Memories.supersede_memory(target, attrs) do
          {:ok, _} -> :superseded
          _ -> :noop
        end

      _ ->
        :noop
    end
  end

  defp execute_op(_, _, _), do: :noop

  defp fetch_private_mutable_memory(kitt_id, id) do
    case Repo.get(Memory, id) do
      %Memory{
        kitt_id: ^kitt_id,
        is_locked: false,
        memory_tier: tier,
        superseded_by_id: nil
      } = m
      when tier in ["social", "skill", "episodic", "semantic"] ->
        m

      _ ->
        nil
    end
  end

  defp build_memory_attrs(op, content, fallback_old) do
    tier =
      case op["tier"] do
        t when t in ["social", "skill", "episodic", "semantic"] -> t
        _ -> (fallback_old && fallback_old.memory_tier) || "episodic"
      end

    scope =
      case op["scope"] do
        s when s in ["timeless", "situational"] -> s
        _ -> (fallback_old && fallback_old.temporal_scope) || "timeless"
      end

    importance =
      case op["importance"] do
        i when is_integer(i) -> min(5, max(1, i))
        _ -> (fallback_old && fallback_old.importance) || 3
      end

    subject_name =
      case op["subject_name"] do
        s when is_binary(s) and s != "" -> String.trim(s)
        _ -> fallback_old && fallback_old.subject_name
      end

    subject_type =
      case op["subject_type"] do
        t when t in ["human", "kitt", "skill", "environment"] -> t
        _ -> fallback_old && fallback_old.subject_type
      end

    base_meta = (fallback_old && fallback_old.metadata) || %{}

    metadata =
      case op["code_hint"] do
        code when is_binary(code) and code != "" ->
          Map.put(base_meta, "code_hint", String.trim(code))

        _ ->
          base_meta
      end

    %{
      content: content,
      memory_tier: tier,
      subject_name: subject_name,
      subject_type: subject_type,
      subject_kitt_id: fallback_old && fallback_old.subject_kitt_id,
      temporal_scope: scope,
      importance: importance,
      is_locked: false,
      source: "hippocampus",
      metadata: metadata
    }
  end

  defp default_llm_call(%Kitt{} = kitt, sys_prompt, user_prompt) do
    model = Prompts.get_summary_model()

    payload =
      Prompts.llm_opts(kitt, model)
      |> Map.drop([:reasoning, :response_format, :structured_outputs])
      |> Map.put(:messages, [
        %{role: "system", content: sys_prompt},
        %{role: "user", content: user_prompt}
      ])

    OpenRouter.chat_completion(payload)
  end

  defp extract_json_object(str) do
    case Regex.run(~r/\{[\s\S]*\}/u, str) do
      [json] -> json
      _ -> str
    end
  end
end
