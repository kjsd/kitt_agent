defmodule KittAgent.Memories.Recall do
  @moduledoc """
  Multi-Kitt + Shared World Hybrid Cognitive Recall Engine.

  Retrieves memories belonging ONLY to `kitt_id` (private subjective mind) OR `kitt_id == nil`
  (Shared World board), strictly isolating private memories across different Kitts while
  combining 3 retrieval legs:

  1. **Actor / Skill Subject Leg (< 0.5ms)**: Direct match on `subject_kitt_id` or `subject_name`
     for people (`social`), fellow Kitts (`social`), and named mBot2 moves (`skill`).
  2. **Semantic Vector Leg (`pgvector` HNSW)**: Meaning similarity (`distance <= 0.38`).
  3. **Lexical Content Leg (`pg_trgm` + Salient Tokens)**: Exact proper-noun & keyword rescue,
     also serving as a full standalone recall engine when no Embedding API key is configured.
  """

  import Ecto.Query, warn: false

  alias KittAgent.Datasets.{Kitt, Memory}
  alias KittAgent.Repo
  alias KittAgent.Requests.Embeddings

  @default_limit 4
  @subject_candidate_limit 8
  @semantic_candidate_limit 15
  @lexical_candidate_limit 10

  @max_cosine_distance 0.38
  @distance_norm_cap 0.45
  @min_activation_with_vector 0.42
  @min_activation_lexical_only 0.44

  @reflex_default_limit 2
  @reflex_min_lexical_score 0.55

  @timeless_half_life_days 365.0
  @situational_half_life_days 21.0
  @situational_label_age_days 7
  @recall_touch_cooldown_seconds 300

  @searchable_tiers ~w(social skill episodic semantic)

  @generic_kanji_stopwords MapSet.new(~w(
    今日 明日 昨日 最近 今回 前回 次回 時間 気持ち 感じ 自分 一緒 大丈夫
    確認 お願い 連絡 話 事 物 時 人 今 何 私 僕 俺 彼 彼女 普通 本当 結構
    準備 テスト 設定 変更 追加 修正 実行 動作 前進 後退 回転 右折 左折 停止
  ))

  @doc """
  Embeds `query_text` (unless `opts[:embedding]` is given or embeddings are unavailable)
  and performs multi-Kitt scoped hybrid cognitive search.
  """
  def search(kitt_or_id, query_text, opts \\ [])

  def search(%Kitt{id: id}, query_text, opts), do: search(id, query_text, opts)

  def search(kitt_id, query_text, opts) when is_binary(kitt_id) and is_binary(query_text) do
    trimmed = String.trim(query_text)

    if trimmed == "" and is_nil(opts[:speaker_name]) and is_nil(opts[:speaker_kitt_id]) do
      []
    else
      vector =
        case Keyword.fetch(opts, :embedding) do
          {:ok, emb} ->
            emb

          :error ->
            case Embeddings.embed_text(trimmed, opts) do
              {:ok, emb} -> emb
              _ -> nil
            end
        end

      search_by_vector_and_text(kitt_id, vector, trimmed, opts)
    end
  end

  def search(_, _, _), do: []

  @doc """
  Executes 3-leg hybrid recall scoped to `(kitt_id == ^kitt_id or is_nil(kitt_id))`.
  """
  def search_by_vector_and_text(kitt_id, embedding, query_text \\ "", opts \\ [])

  def search_by_vector_and_text(kitt_id, embedding, query_text, opts)
      when is_binary(kitt_id) and kitt_id != "" do
    limit = Keyword.get(opts, :limit, @default_limit)
    has_vec? = is_list(embedding) and embedding != []

    default_min =
      if has_vec?, do: @min_activation_with_vector, else: @min_activation_lexical_only

    min_score = Keyword.get(opts, :min_score, default_min)
    max_dist = Keyword.get(opts, :max_distance, @max_cosine_distance)
    include_world? = Keyword.get(opts, :include_world, true)
    speaker_name = normalize_name(Keyword.get(opts, :speaker_name))
    speaker_kitt_id = Keyword.get(opts, :speaker_kitt_id)
    now = Keyword.get(opts, :now, DateTime.utc_now())

    tokens = extract_salient_tokens(query_text)
    subject_terms = Enum.uniq(Enum.reject([speaker_name | tokens], &is_nil/1))

    subj_candidates =
      fetch_subject_candidates(kitt_id, include_world?, subject_terms, speaker_kitt_id)

    sem_candidates =
      if has_vec? do
        fetch_semantic_candidates(kitt_id, include_world?, embedding, max_dist)
      else
        []
      end

    lex_candidates =
      if String.trim(query_text) != "" do
        fetch_lexical_candidates(kitt_id, include_world?, query_text, tokens)
      else
        []
      end

    merged = merge_candidates(subj_candidates, sem_candidates, lex_candidates)

    ranked =
      merged
      |> Enum.map(fn {memory, meta} ->
        score =
          compute_activation(
            memory,
            meta,
            embedding,
            tokens,
            speaker_name,
            speaker_kitt_id,
            now
          )

        {memory, score}
      end)
      |> Enum.filter(fn {_m, score} -> score >= min_score end)
      |> Enum.sort_by(fn {m, score} -> {score, m.id} end, :desc)
      |> Enum.take(limit)

    memories = Enum.map(ranked, &elem(&1, 0))

    if memories != [] and Keyword.get(opts, :touch_recall, true) do
      touch_recalled_memories(memories, now, Keyword.get(opts, :sync_touch, false))
    end

    memories
  end

  def search_by_vector_and_text(_, _, _, _), do: []

  @doc """
  Zero-WAN (~0.5-1.5ms) local Postgres reflex for `Prompts.make/2`.
  Immediately surfaces `social` memories for the active speaker/mentioned name or `skill`
  memories for a requested move name without blocking speech streaming on remote APIs.
  """
  def fast_lexical_reflex(kitt_or_id, query_text, opts \\ [])

  def fast_lexical_reflex(%Kitt{id: id}, query_text, opts),
    do: fast_lexical_reflex(id, query_text, opts)

  def fast_lexical_reflex(kitt_id, query_text, opts)
      when is_binary(kitt_id) and kitt_id != "" and is_binary(query_text) do
    speaker_name = normalize_name(Keyword.get(opts, :speaker_name))
    speaker_kitt_id = Keyword.get(opts, :speaker_kitt_id)
    tokens = extract_salient_tokens(query_text)
    subject_terms = Enum.uniq(Enum.reject([speaker_name | tokens], &is_nil/1))

    if subject_terms == [] and is_nil(speaker_kitt_id) do
      []
    else
      limit = Keyword.get(opts, :limit, @reflex_default_limit)
      min_lex = Keyword.get(opts, :min_lexical_score, @reflex_min_lexical_score)
      include_world? = Keyword.get(opts, :include_world, true)
      now = Keyword.get(opts, :now, DateTime.utc_now())

      subj_hits =
        fetch_subject_candidates(kitt_id, include_world?, subject_terms, speaker_kitt_id)

      lex_hits =
        if tokens != [] do
          fetch_lexical_candidates(kitt_id, include_world?, query_text, tokens)
        else
          []
        end

      merge_candidates(subj_hits, [], lex_hits)
      |> Enum.map(fn {m, meta} ->
        s_subj = subject_match_score(m, subject_terms, speaker_name, speaker_kitt_id)
        s_lex = max(s_subj, lexical_score(m.content, tokens, meta.trgm_sim))
        s_imp = importance_score(m.importance)
        s_vit = vitality_score(m, now)
        combined = 0.72 * s_lex + 0.16 * s_imp + 0.12 * s_vit
        {m, s_lex, combined}
      end)
      |> Enum.filter(fn {_m, s_lex, _c} -> s_lex >= min_lex end)
      |> Enum.sort_by(fn {m, _s_lex, combined} -> {combined, m.id} end, :desc)
      |> Enum.take(limit)
      |> Enum.map(&elem(&1, 0))
    end
  end

  def fast_lexical_reflex(_, _, _), do: []

  @doc """
  Extracts salient proper nouns, names, skill names, katakana words, and technical identifiers.
  """
  def extract_salient_tokens(text) when is_binary(text) do
    cleaned = Regex.replace(~r/\[[a-zA-Z_:]+\]/, text, " ")

    alnum =
      Regex.scan(~r/[A-Za-z][A-Za-z0-9_.\-]{1,24}|[0-9]{2,5}[A-Za-z]+/u, cleaned)
      |> List.flatten()

    katakana =
      Regex.scan(~r/[ァ-ヴー]{2,20}/u, cleaned)
      |> List.flatten()

    kanji =
      Regex.scan(~r/[一-龥々〆ヵヶ]{2,12}/u, cleaned)
      |> List.flatten()
      |> Enum.reject(&MapSet.member?(@generic_kanji_stopwords, &1))

    # Capture self-introduction or vocative hiragana names like "たろうくん" / "はなちゃん" / "ぼく、たろう"
    hiragana_names =
      Regex.scan(~r/([ぁ-ん]{2,6})(?:くん|ちゃん|さん|先生|せんせい)/u, cleaned, capture: :all_but_first)
      |> List.flatten()

    (hiragana_names ++ alnum ++ katakana ++ kanji)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(String.length(&1) < 2))
    |> Enum.uniq_by(&String.downcase/1)
    |> Enum.take(8)
  end

  def extract_salient_tokens(_), do: []

  @doc """
  Formats a recalled `Memory` line with scope, actor/skill badge, and situational date context.
  """
  def format_memory_line(%Memory{} = m, timezone \\ "Asia/Tokyo", now \\ DateTime.utc_now()) do
    dt_utc =
      case m.inserted_at do
        %NaiveDateTime{} = ndt -> DateTime.from_naive!(ndt, "Etc/UTC")
        %DateTime{} = dt -> dt
        _ -> now
      end

    dt_local =
      case DateTime.shift_zone(dt_utc, timezone || "Asia/Tokyo") do
        {:ok, shifted} -> shifted
        _ -> dt_utc
      end

    date_str = Calendar.strftime(dt_local, "%Y-%m-%d")
    age_days = div(max(0, DateTime.diff(now, dt_utc, :second)), 86_400)

    badge =
      cond do
        is_nil(m.kitt_id) ->
          "[🌍 共有ワールド知識]"

        m.memory_tier == "social" and is_binary(m.subject_name) ->
          kind = if m.subject_type == "kitt", do: "仲間Kitt", else: "相手"
          "[🤝 #{kind}: #{m.subject_name}]"

        m.memory_tier == "skill" ->
          label = if is_binary(m.subject_name), do: ": #{m.subject_name}", else: ""
          "[⚡ 得意技#{label}]"

        m.temporal_scope == "situational" and age_days >= @situational_label_age_days ->
          "[当時の状況: #{date_str}]"

        true ->
          "[#{date_str}]"
      end

    code_suffix =
      case m.metadata && m.metadata["code_hint"] do
        code when is_binary(code) and code != "" -> " (Code hint: `#{code}`)"
        _ -> ""
      end

    "  - #{badge} #{m.content}#{code_suffix}"
  end

  # --- Private Query & Scoring Helpers ---

  defp base_scoped_query(kitt_id, true) do
    from m in Memory,
      where:
        (m.kitt_id == ^kitt_id or is_nil(m.kitt_id)) and
          is_nil(m.superseded_by_id) and
          m.memory_tier in ^@searchable_tiers
  end

  defp base_scoped_query(kitt_id, false) do
    from m in Memory,
      where:
        m.kitt_id == ^kitt_id and
          is_nil(m.superseded_by_id) and
          m.memory_tier in ^@searchable_tiers
  end

  defp fetch_subject_candidates(_kitt_id, _include_world?, [], nil), do: []

  defp fetch_subject_candidates(kitt_id, include_world?, subject_terms, speaker_kitt_id) do
    base_cond =
      if is_binary(speaker_kitt_id) and speaker_kitt_id != "" do
        dynamic([m], m.subject_kitt_id == ^speaker_kitt_id)
      else
        dynamic([m], false)
      end

    cond_expr =
      Enum.reduce(subject_terms, base_cond, fn term, acc ->
        escaped = escape_like(term)
        pattern = "%#{escaped}%"
        dynamic([m], ^acc or (not is_nil(m.subject_name) and ilike(m.subject_name, ^pattern)))
      end)

    base_scoped_query(kitt_id, include_world?)
    |> where(^cond_expr)
    |> order_by([m], desc: m.importance, desc: m.inserted_at)
    |> limit(^@subject_candidate_limit)
    |> Repo.all()
  end

  defp fetch_semantic_candidates(kitt_id, include_world?, embedding, max_dist) do
    pg_vec = Pgvector.new(embedding)

    base_scoped_query(kitt_id, include_world?)
    |> where([m], not is_nil(m.embedding))
    |> where([m], fragment("(? <=> ?) <= ?", m.embedding, ^pg_vec, ^max_dist))
    |> select([m], {m, fragment("? <=> ?", m.embedding, ^pg_vec)})
    |> order_by([m], fragment("? <=> ?", m.embedding, ^pg_vec))
    |> limit(^@semantic_candidate_limit)
    |> Repo.all()
  end

  defp fetch_lexical_candidates(kitt_id, include_world?, query_text, tokens) do
    short_query = String.slice(query_text, 0, 120)

    dynamic_cond =
      Enum.reduce(
        tokens,
        dynamic([m], fragment("similarity(?, ?) >= 0.12", m.content, ^short_query)),
        fn tok, acc ->
          escaped = escape_like(tok)
          pattern = "%#{escaped}%"
          dynamic([m], ^acc or ilike(m.content, ^pattern))
        end
      )

    base_scoped_query(kitt_id, include_world?)
    |> where(^dynamic_cond)
    |> select([m], {m, fragment("similarity(?, ?)", m.content, ^short_query)})
    |> order_by([m],
      desc: fragment("similarity(?, ?)", m.content, ^short_query),
      desc: m.importance,
      desc: m.inserted_at
    )
    |> limit(^@lexical_candidate_limit)
    |> Repo.all()
  end

  defp merge_candidates(subj_list, sem_list, lex_list) do
    acc0 =
      Enum.reduce(subj_list, %{}, fn m, map ->
        Map.put(map, m.id, {m, %{distance: nil, trgm_sim: 0.0, subject_hit?: true}})
      end)

    acc1 =
      Enum.reduce(sem_list, acc0, fn {m, dist}, map ->
        case Map.get(map, m.id) do
          nil ->
            Map.put(map, m.id, {m, %{distance: dist, trgm_sim: 0.0, subject_hit?: false}})

          {existing, meta} ->
            Map.put(map, m.id, {existing, %{meta | distance: dist}})
        end
      end)

    Enum.reduce(lex_list, acc1, fn {m, sim}, map ->
      case Map.get(map, m.id) do
        nil ->
          Map.put(map, m.id, {m, %{distance: nil, trgm_sim: sim || 0.0, subject_hit?: false}})

        {existing, meta} ->
          Map.put(map, m.id, {existing, %{meta | trgm_sim: max(meta.trgm_sim, sim || 0.0)}})
      end
    end)
    |> Map.values()
  end

  defp compute_activation(
         memory,
         meta,
         query_embedding,
         tokens,
         speaker_name,
         speaker_kitt_id,
         now
       ) do
    subject_terms = Enum.uniq(Enum.reject([speaker_name | tokens], &is_nil/1))
    s_sem = semantic_score(memory, meta.distance, query_embedding)
    s_subj = subject_match_score(memory, subject_terms, speaker_name, speaker_kitt_id)
    s_lex = max(s_subj, lexical_score(memory.content, tokens, meta.trgm_sim))
    s_imp = importance_score(memory.importance)
    s_vit = vitality_score(memory, now)

    base =
      if is_list(query_embedding) and query_embedding != [] do
        raw = 0.54 * s_sem + 0.24 * s_lex + 0.12 * s_imp + 0.10 * s_vit
        if s_lex >= 0.72, do: raw + 0.16, else: raw
      else
        0.66 * s_lex + 0.18 * s_imp + 0.16 * s_vit
      end

    # Extra social affinity boost when the active speaker matches this social memory directly!
    speaker_bonus = if s_subj >= 0.90, do: 0.14, else: 0.0
    min(1.0, max(0.0, base + speaker_bonus))
  end

  defp subject_match_score(%Memory{} = m, subject_terms, speaker_name, speaker_kitt_id) do
    cond do
      is_binary(speaker_kitt_id) and speaker_kitt_id != "" and
          m.subject_kitt_id == speaker_kitt_id ->
        1.0

      is_binary(speaker_name) and is_binary(m.subject_name) and
          String.downcase(m.subject_name) == String.downcase(speaker_name) ->
        0.96

      is_binary(m.subject_name) and
          Enum.any?(subject_terms, fn t ->
            down_sub = String.downcase(m.subject_name)
            down_tok = String.downcase(t)
            String.contains?(down_sub, down_tok) or String.contains?(down_tok, down_sub)
          end) ->
        0.85

      true ->
        0.0
    end
  end

  defp semantic_score(_memory, dist, _query_embedding) when is_number(dist) do
    max(0.0, 1.0 - dist / @distance_norm_cap)
  end

  defp semantic_score(%Memory{embedding: %Pgvector{} = mem_vec}, nil, query_embedding)
       when is_list(query_embedding) and query_embedding != [] do
    mem_list = Pgvector.to_list(mem_vec)

    case cosine_distance(mem_list, query_embedding) do
      dist when is_float(dist) -> max(0.0, 1.0 - dist / @distance_norm_cap)
      _ -> 0.0
    end
  end

  defp semantic_score(_, _, _), do: 0.0

  defp cosine_distance(v1, v2) when length(v1) == length(v2) do
    {dot, n1, n2} =
      Enum.zip_reduce(v1, v2, {0.0, 0.0, 0.0}, fn a, b, {d, s1, s2} ->
        {d + a * b, s1 + a * a, s2 + b * b}
      end)

    denom = :math.sqrt(n1) * :math.sqrt(n2)
    if denom > 1.0e-9, do: max(0.0, 1.0 - dot / denom), else: 1.0
  end

  defp cosine_distance(_, _), do: nil

  defp lexical_score(content, tokens, trgm_sim) do
    down_content = String.downcase(content || "")

    token_score =
      case tokens do
        [] ->
          0.0

        list ->
          matched =
            Enum.count(list, fn tok ->
              String.contains?(down_content, String.downcase(tok))
            end)

          cond do
            matched == 0 -> 0.0
            matched == 1 -> 0.72
            true -> min(1.0, 0.72 + (matched - 1) * 0.14)
          end
      end

    sim = max(0.0, min(1.0, (trgm_sim || 0.0) * 1.5))
    max(token_score, sim)
  end

  defp importance_score(imp) when is_integer(imp), do: (min(5, max(1, imp)) - 1) / 4.0
  defp importance_score(_), do: 0.5

  defp vitality_score(%Memory{} = m, now) do
    anchor_dt =
      cond do
        match?(%DateTime{}, m.last_recalled_at) ->
          m.last_recalled_at

        match?(%NaiveDateTime{}, m.inserted_at) ->
          DateTime.from_naive!(m.inserted_at, "Etc/UTC")

        match?(%DateTime{}, m.inserted_at) ->
          m.inserted_at

        true ->
          now
      end

    age_days = max(0.0, DateTime.diff(now, anchor_dt, :second) / 86_400.0)

    half_life =
      if m.temporal_scope == "situational",
        do: @situational_half_life_days,
        else: @timeless_half_life_days

    recency = :math.pow(0.5, age_days / half_life)
    reinforcement = min(1.0, :math.log((m.recall_count || 0) + 1) / 3.0)
    0.65 * recency + 0.35 * reinforcement
  end

  defp touch_recalled_memories(memories, now, sync?) do
    eligible_ids =
      memories
      |> Enum.filter(fn m ->
        case m.last_recalled_at do
          %DateTime{} = last_dt ->
            DateTime.diff(now, last_dt, :second) >= @recall_touch_cooldown_seconds

          _ ->
            true
        end
      end)
      |> Enum.map(& &1.id)
      |> Enum.reject(&is_nil/1)

    if eligible_ids != [] do
      updater = fn ->
        now_truncated = DateTime.truncate(now, :second)

        from(m in Memory, where: m.id in ^eligible_ids)
        |> Repo.update_all(
          inc: [recall_count: 1],
          set: [last_recalled_at: now_truncated]
        )
      end

      if sync? or not Embeddings.embeddings_enabled?() do
        updater.()
      else
        Task.start(updater)
      end
    end
  end

  defp normalize_name(str) when is_binary(str) do
    trimmed = String.trim(str)
    if trimmed in ["", "user", "User", "unknown"], do: nil, else: trimmed
  end

  defp normalize_name(_), do: nil

  defp escape_like(str) do
    str
    |> String.replace("\\", "\\\\")
    |> String.replace("%", "\\%")
    |> String.replace("_", "\\_")
  end
end
