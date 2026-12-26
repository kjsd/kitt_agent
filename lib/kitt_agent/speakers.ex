defmodule KittAgent.Speakers do
  @moduledoc """
  Zero-Enrollment Cognitive Speaker Identification & Profile Management (`Phase 2A`).

  Combines three complementary signals:
  1. **256-dim Neural Voiceprint (`WeSpeaker` via `VoiceprintClient` + `pgvector` HNSW)**:
     Primary biometric matcher (`:high` confidence at `>= 0.72` with margin, `:medium` at `>= 0.57`).
  2. **Pure-Elixir Acoustic Prosody (`AcousticFeatures`)**:
     Fundamental frequency (`pitch_hz_mean`, `pitch_hz_std`) and speaking pace (`speech_rate_cps`),
     separating adult men (~120Hz), adult women (~215Hz), and children (~280Hz+).
  3. **Linguistic Style Signatures (`style_markers`)**:
     Characteristic first-person pronouns (`"俺"`, `"ぼく"`, `"わたし"`, `"うち"`, etc.) and dialectal
     endings (`"やろ"`, `"だぜ"`, `"じゃん"`, etc.) — enabling graceful `:medium`-confidence hints
     even when the external voiceprint server is offline.

  When a speaker introduces themselves naturally ("ぼく、たろうだよ！", "俺は賢嗣だ"), their voiceprint
  and acoustic/linguistic profile are automatically enrolled or refined via EMA (unless `is_locked`).
  """

  import Ecto.Query, warn: false
  import Pgvector.Ecto.Query
  require Logger

  alias KittAgent.Datasets.{Kitt, SpeakerProfile}
  alias KittAgent.{Kitts, MemoryMind, Repo}
  alias KittAgent.Voice.{AcousticFeatures, VoiceprintClient}

  @min_enroll_voiced_ms 450
  @high_voiceprint_threshold 0.72
  @high_voiceprint_margin 0.05
  @medium_voiceprint_threshold 0.57
  @auto_adapt_similarity 0.78
  @max_style_markers 12
  @tts_history_table :kitt_speakers_tts_history
  @tts_echo_grace_ms 5_000
  @playback_active_max_ms 90_000
  @tts_history_retention_ms 180_000
  @trigram_containment_threshold 0.48

  # Words that follow "僕は〜" / "俺は〜" / "〜だよ" that are states/predicates, NOT person names!
  @non_name_predicates MapSet.new([
                         "元気",
                         "大丈夫",
                         "平気",
                         "本当",
                         "ほんと",
                         "本気",
                         "賛成",
                         "反対",
                         "暇",
                         "忙しい",
                         "眠い",
                         "寒い",
                         "暑い",
                         "好き",
                         "嫌い",
                         "得意",
                         "苦手",
                         "ここ",
                         "そこ",
                         "今日",
                         "明日",
                         "昨日",
                         "一番",
                         "最初",
                         "最後",
                         "人間",
                         "先生",
                         "生徒",
                         "子供",
                         "大人",
                         "男",
                         "女",
                         "友達",
                         "相棒",
                         "仲間",
                         "準備万端",
                         "おなかすいた",
                         "お腹すいた"
                       ])

  @first_person_markers [
    "俺様",
    "俺",
    "おれ",
    "僕",
    "ぼく",
    "私",
    "わたし",
    "あたし",
    "わし",
    "おいら",
    "うち",
    "自分"
  ]

  @ending_markers [
    "やろ",
    "やん",
    "あかん",
    "せやな",
    "だぜ",
    "だよな",
    "なのだ",
    "じゃん",
    "かしら",
    "だよね",
    "っす"
  ]

  # --- CRUD API ---

  def list_profiles do
    from(p in SpeakerProfile,
      order_by: [desc: p.is_locked, desc: p.last_seen_at, desc: p.sample_count, asc: p.name]
    )
    |> Repo.all()
  end

  def get_profile(id), do: Repo.get(SpeakerProfile, id)
  def get_profile!(id), do: Repo.get!(SpeakerProfile, id)

  def get_profile_by_name(name) when is_binary(name) do
    trimmed = String.trim(name)

    if trimmed == "" do
      nil
    else
      from(p in SpeakerProfile,
        where: fragment("lower(?) = lower(?)", p.name, ^trimmed),
        limit: 1
      )
      |> Repo.one()
    end
  end

  def get_profile_by_name(_), do: nil

  def create_profile(attrs) when is_map(attrs) do
    normalized = maybe_wrap_voiceprint(attrs)

    %SpeakerProfile{}
    |> SpeakerProfile.changeset(normalized)
    |> Repo.insert()
  end

  def update_profile(%SpeakerProfile{} = profile, attrs) when is_map(attrs) do
    normalized = maybe_wrap_voiceprint(attrs)

    profile
    |> SpeakerProfile.changeset(normalized)
    |> Repo.update()
  end

  def delete_profile(%SpeakerProfile{} = profile), do: Repo.delete(profile)

  def toggle_lock(%SpeakerProfile{is_locked: locked} = profile) do
    update_profile(profile, %{is_locked: not locked})
  end

  def change_profile(%SpeakerProfile{} = profile, attrs \\ %{}) do
    SpeakerProfile.changeset(profile, attrs)
  end

  # --- Audio Observation Extraction (Runs in Parallel with Whisper STT) ---

  @doc """
  Analyzes an audio binary or `%Plug.Upload{}` to produce an `audio_obs` map containing
  both Pure-Elixir acoustic features (`< 1ms`) and optional 256d neural voiceprint.
  """
  def observe_audio(audio_source, opts \\ [])

  def observe_audio(%{path: path, filename: filename}, opts) when is_binary(path) do
    case File.read(path) do
      {:ok, bin} -> observe_audio(bin, Keyword.put_new(opts, :filename, filename || "speech.wav"))
      _ -> empty_audio_obs()
    end
  end

  def observe_audio(audio_binary, opts) when is_binary(audio_binary) do
    embed_task =
      if byte_size(audio_binary) >= 2_048 do
        callers = [self() | Process.get(:"$callers", [])]

        Task.async(fn ->
          Process.put(:"$callers", callers)
          VoiceprintClient.embed_audio(audio_binary, opts)
        end)
      else
        nil
      end

    acoustics = AcousticFeatures.analyze_binary(audio_binary)

    enough_voiced? =
      case acoustics do
        %{valid_pcm?: true, voiced_duration_ms: v_ms} ->
          v_ms >= @min_enroll_voiced_ms

        %{valid_pcm?: false} ->
          byte_size(audio_binary) >= 2_048
      end

    voiceprint =
      cond do
        is_nil(embed_task) ->
          nil

        not enough_voiced? ->
          Task.shutdown(embed_task, :brutal_kill)
          nil

        true ->
          case Task.yield(embed_task, 1_600) || Task.shutdown(embed_task, :brutal_kill) do
            {:ok, {:ok, vec}} -> vec
            _ -> nil
          end
      end

    Map.put(acoustics, :voiceprint, voiceprint)
  end

  def observe_audio(_, _), do: empty_audio_obs()

  def empty_audio_obs do
    %{
      valid_pcm?: false,
      sample_rate: nil,
      total_duration_ms: nil,
      active_duration_ms: nil,
      voiced_duration_ms: nil,
      pitch_hz_mean: nil,
      pitch_hz_std: nil,
      rms_db: nil,
      voiceprint: nil
    }
  end

  @doc """
  Selects the richer of two `audio_obs` maps when coalescing split child utterances.
  Prefers observations that carry a neural `voiceprint` and longer `voiced_duration_ms`.
  """
  def prefer_richer_audio_obs(nil, b), do: b
  def prefer_richer_audio_obs(a, nil), do: a

  def prefer_richer_audio_obs(a, b) when is_map(a) and is_map(b) do
    score_a = if(is_list(a[:voiceprint]), do: 100_000, else: 0) + (a[:voiced_duration_ms] || 0)
    score_b = if(is_list(b[:voiceprint]), do: 100_000, else: 0) + (b[:voiced_duration_ms] || 0)
    if score_b >= score_a, do: b, else: a
  end

  # --- Per-Kitt Full-Duplex Speaker Self-Echo Guard (Voice-Reference Agnostic!) ---

  @doc """
  Records a TTS sentence or full message spoken by `kitt_id` in chronological order.
  Works identically regardless of which reference voice `kitt_id` uses (or even if switched live).
  """
  def record_kitt_tts_utterance(
        kitt_id,
        text,
        duration_ms \\ 6_000,
        now_ms \\ System.monotonic_time(:millisecond)
      )
      when is_binary(kitt_id) and is_binary(text) do
    norm = normalize_speech_for_echo(text)

    if String.length(norm) >= 2 do
      table = ensure_tts_history_table()
      prune_stale_tts_utterances(table, now_ms)
      dur = if is_integer(duration_ms) and duration_ms > 0, do: duration_ms, else: 6_000
      expires_at = now_ms + dur + @tts_echo_grace_ms
      seq = System.unique_integer([:positive, :monotonic])
      :ets.insert(table, {{:utterance, kitt_id, seq}, seq, now_ms, expires_at, norm})
    end

    :ok
  end

  @doc """
  Tracks real-time client playback state (`playing? == true | false`) reported by `kitt_talker`,
  preventing fast GPU synthesis from expiring TTS echo history while the phone is still speaking
  a 20-30s monologue!
  """
  def mark_kitt_playback_state(
        kitt_id,
        playing?,
        now_ms \\ System.monotonic_time(:millisecond)
      )
      when is_binary(kitt_id) and is_boolean(playing?) do
    table = ensure_tts_history_table()
    :ets.insert(table, {{:playback, kitt_id}, playing?, now_ms})
    :ok
  end

  def clear_recent_tts_utterances(kitt_id \\ :all) do
    table = ensure_tts_history_table()

    case kitt_id do
      :all ->
        :ets.delete_all_objects(table)

      id when is_binary(id) ->
        :ets.foldl(
          fn {key, _a, _b, _c, _d}, acc ->
               case key do
                 {:utterance, ^id, _} -> :ets.delete(table, key)
                 _ -> :ok
               end

               acc

             {{:playback, ^id} = key, _p, _t}, acc ->
               :ets.delete(table, key)
               acc

             _, acc ->
               acc
          end,
          :ok,
          table
        )
    end

    :ok
  end

  @doc """
  Returns `true` ONLY when an incoming microphone segment matches `kitt_id`'s own TTS speech.

  Uses chronological corpus concatenation + character 3-gram containment ratio (`>= 0.48`)
  so multi-sentence echoes with skipped clauses or minor Whisper typos (e.g. `"ユニーク"` -> `"クリック"`)
  are 100% caught even 25 seconds into a long monologue, while emergency commands (`"止まれ！"`)
  and genuine human speech pass through cleanly.
  """
  def self_echo_turn?(kitt_id, transcript_text, _audio_obs \\ nil, opts \\ [])
      when is_binary(kitt_id) do
    now_ms = Keyword.get_lazy(opts, :now_ms, fn -> System.monotonic_time(:millisecond) end)
    client_speaker_flag? = Keyword.get(opts, :speaker_active, false) == true
    playback_recent? = kitt_playback_recently_active?(kitt_id, now_ms)
    norm_in = normalize_speech_for_echo(transcript_text || "")

    # When the client speaker is actively playing (or finished within 5s reverb/STT window),
    # retain the full recent speech history of this Kitt regardless of how fast GPU synthesis finished!
    include_all_recent? = client_speaker_flag? or playback_recent?
    active_tts_norms = recent_active_tts_norms(kitt_id, now_ms, include_all_recent?)
    speaker_active? = include_all_recent? or active_tts_norms != []

    if not speaker_active? or String.length(norm_in) < 2 or active_tts_norms == [] do
      false
    else
      emergency? = KittAgent.Voice.TurnCoalescer.immediate_command?(transcript_text || "")
      echo_matches_corpus?(norm_in, active_tts_norms, emergency?)
    end
  end

  @doc false
  def normalize_speech_for_echo(text) when is_binary(text) do
    text
    |> String.replace(~r/\[[^\]]*\]/u, "")
    |> String.replace(~r/\*[^*]*\*/u, "")
    |> String.replace(~r/[\p{P}\p{S}\s、。．・…ー〜～！？!\?,，「」『』（）\(\)]/u, "")
    |> katakana_to_hiragana()
    |> String.downcase()
  end

  def normalize_speech_for_echo(_), do: ""

  defp katakana_to_hiragana(str) do
    for <<cp::utf8 <- str>>, into: "" do
      if cp >= 0x30A1 and cp <= 0x30F6 do
        <<(cp - 0x60)::utf8>>
      else
        <<cp::utf8>>
      end
    end
  end

  defp echo_matches_corpus?(norm_in, active_norms, emergency?) do
    in_len = String.length(norm_in)
    corpus = Enum.join(active_norms, "")

    cond do
      # Never swallow emergency stop commands ("止まれ！", "ストップ！", "待って！") via partial substring!
      emergency? ->
        Enum.any?(active_norms, &(&1 == norm_in))

      in_len in 2..3 ->
        Enum.any?(active_norms, &(&1 == norm_in))

      String.contains?(corpus, norm_in) ->
        true

      Enum.any?(active_norms, fn tts_norm ->
        String.length(tts_norm) >= 5 and String.contains?(norm_in, tts_norm)
      end) ->
        true

      in_len >= 6 and String.length(corpus) >= 4 ->
        trigram_containment(norm_in, corpus) >= @trigram_containment_threshold

      in_len in 4..5 ->
        Enum.any?(active_norms, fn tts_norm ->
          String.length(tts_norm) >= 4 and bigram_dice(norm_in, tts_norm) >= 0.65
        end)

      true ->
        false
    end
  end

  defp trigram_containment(norm_in, corpus) do
    chars = String.graphemes(norm_in)

    if length(chars) < 3 do
      0.0
    else
      trigrams =
        chars
        |> Enum.chunk_every(3, 1, :discard)
        |> Enum.map(&Enum.join/1)

      total = length(trigrams)
      hits = Enum.count(trigrams, &String.contains?(corpus, &1))
      hits / total
    end
  end

  defp bigram_dice(a, b) do
    bg_a = char_bigrams(a)
    bg_b = char_bigrams(b)
    total = MapSet.size(bg_a) + MapSet.size(bg_b)
    if total == 0, do: 0.0, else: 2.0 * MapSet.size(MapSet.intersection(bg_a, bg_b)) / total
  end

  defp char_bigrams(str) do
    chars = String.graphemes(str)

    case chars do
      [_] ->
        MapSet.new(chars)

      _ ->
        chars
        |> Enum.chunk_every(2, 1, :discard)
        |> Enum.map(&Enum.join/1)
        |> MapSet.new()
    end
  end

  defp ensure_tts_history_table do
    case :ets.whereis(@tts_history_table) do
      :undefined ->
        heir_pid = :erlang.whereis(:init)

        opts =
          [:named_table, :public, :set, {:read_concurrency, true}] ++
            if(is_pid(heir_pid), do: [{:heir, heir_pid, :none}], else: [])

        try do
          :ets.new(@tts_history_table, opts)
        rescue
          ArgumentError -> @tts_history_table
        end

      _ref ->
        @tts_history_table
    end
  end

  defp prune_stale_tts_utterances(table, now_ms) do
    cutoff = now_ms - @tts_history_retention_ms

    :ets.foldl(
      fn
        {{:utterance, _, _} = key, _seq, started_at, _exp, _norm}, acc ->
          if started_at < cutoff, do: :ets.delete(table, key)
          acc

        _, acc ->
          acc
      end,
      :ok,
      table
    )
  end

  defp kitt_playback_recently_active?(kitt_id, now_ms) do
    table = ensure_tts_history_table()

    case :ets.lookup(table, {:playback, kitt_id}) do
      [{{:playback, ^kitt_id}, true, updated_at}] ->
        now_ms - updated_at <= @playback_active_max_ms

      [{{:playback, ^kitt_id}, false, ended_at}] ->
        now_ms - ended_at <= @tts_echo_grace_ms

      _ ->
        false
    end
  end

  defp recent_active_tts_norms(kitt_id, now_ms, include_all_recent?) do
    table = ensure_tts_history_table()
    recent_cutoff = now_ms - @tts_history_retention_ms

    :ets.foldl(
      fn
        {{:utterance, ^kitt_id, _}, seq, started_at, expires_at, norm}, acc ->
          keep? =
            if include_all_recent? do
              started_at >= recent_cutoff and now_ms >= started_at - 200
            else
              now_ms >= started_at - 200 and now_ms <= expires_at
            end

          if keep?, do: [{seq, norm} | acc], else: acc

        _, acc ->
          acc
      end,
      [],
      table
    )
    |> Enum.sort_by(&elem(&1, 0), :asc)
    |> Enum.map(&elem(&1, 1))
    |> Enum.uniq()
  end

  # --- Hybrid Speaker Identification & Zero-Enrollment Learning ---

  @doc """
  Identifies the active speaker from `(transcript_text, audio_obs)` and updates
  both `speaker_profiles` (on self-introduction or high-confidence voiceprint match)
  and `MemoryMind.set_active_speaker/2` for `kitt_or_id`.

  Returns:
  - `%{name: String.t(), confidence: :high | :medium, source: atom(), profile_id: integer() | nil}`
  - or `nil` when unknown / insufficient evidence.
  """
  def identify_and_learn(kitt_or_id, transcript_text, audio_obs \\ nil, opts \\ []) do
    kitt =
      case kitt_or_id do
        %Kitt{} = k -> k
        id when is_binary(id) -> Kitts.get_cached_kitt(id) || %Kitt{id: id, name: "キット"}
        _ -> nil
      end

    kitt_id = kitt && kitt.id
    kitt_name = (kitt && kitt.name) || ""
    text = String.trim(to_string(transcript_text || ""))
    obs = enrich_speech_rate(audio_obs || empty_audio_obs(), text)
    markers = extract_style_markers(text)
    explicit_speaker = clean_explicit_speaker(Keyword.get(opts, :speaker))
    self_intro_name = extract_self_intro_name(text, kitt_name)

    result =
      cond do
        is_binary(explicit_speaker) ->
          profile = enroll_or_adapt_profile(explicit_speaker, obs, markers, force_create: true)

          %{
            name: explicit_speaker,
            confidence: :high,
            source: :explicit,
            profile_id: profile && profile.id
          }

        is_binary(self_intro_name) ->
          profile = enroll_or_adapt_profile(self_intro_name, obs, markers, force_create: true)

          Logger.info(
            "🎙️ Speakers: Auto-enrolled/updated speaker \"#{self_intro_name}\" via self-introduction (samples=#{profile && profile.sample_count})"
          )

          %{
            name: self_intro_name,
            confidence: :high,
            source: :self_intro,
            profile_id: profile && profile.id
          }

        true ->
          case match_existing_profile(obs, markers) do
            {:ok, %SpeakerProfile{} = matched, :high, source, sim} ->
              if sim >= @auto_adapt_similarity and not matched.is_locked do
                _ = enroll_or_adapt_profile(matched.name, obs, markers, force_create: false)
              else
                _ = touch_last_seen(matched)
              end

              %{name: matched.name, confidence: :high, source: source, profile_id: matched.id}

            {:ok, %SpeakerProfile{} = matched, :medium, source, _sim} ->
              _ = touch_last_seen(matched)
              %{name: matched.name, confidence: :medium, source: source, profile_id: matched.id}

            :unknown ->
              nil
          end
      end

    if is_binary(kitt_id) and kitt_id != "" and is_map(result) do
      MemoryMind.set_active_speaker(kitt_id, result)
    end

    result
  end

  # --- Self-Introduction & Linguistic Style Extraction ---

  @doc """
  Extracts an unambiguous speaker self-introduction name from `text`
  (e.g., `"ぼく、たろうだよ！"`, `"俺は賢嗣だ"`, `"私の名前は花子です"`, `"My name is Ken"`),
  while strictly ignoring third-person references (`"たろうくん元気？"`) and predicates (`"ぼくは元気だよ"`).
  """
  def extract_self_intro_name(text, kitt_name \\ "")

  def extract_self_intro_name(text, kitt_name) when is_binary(text) do
    cleaned = String.trim(text)

    patterns = [
      # "僕の名前はたろうです" / "わたしのなまえははなちゃん"
      ~r/(?:私|わたし|あたし|僕|ぼく|俺|おれ|わし|うち)の(?:名前|なまえ)は[、,\s]*([ぁ-んァ-ヶー一-龠々A-Za-z]{2,12}?)(?:ちゃん|くん|さん|先生|です|だよ|だぜ|だ|よ|ね|！|!|。|$)/u,
      # "俺は賢嗣だ" / "ぼく、たろうだよ！" / "わたしはなちゃんです"
      ~r/\A(?:やあ|やっほー|こんにちは|おはよう|こんばんは|あのね|えっと)?[、,！!\s]*(?:私|わたし|あたし|僕|ぼく|俺|おれ|わし)は[、,\s]*([ぁ-んァ-ヶー一-龠々A-Za-z]{2,10}?)(?:ちゃん|くん|さん)?(?:です|だよ|だぜ|だ|やで|やぞ|と申します|っていいます|といいます)(?:[！!。、\s]|$)/u,
      ~r/\A(?:やあ|やっほー|こんにちは|おはよう|こんばんは)?[、,！!\s]*(?:私|わたし|あたし|僕|ぼく|俺|おれ)[、,\s]+([ぁ-んァ-ヶー一-龠々A-Za-z]{2,10}?)(?:ちゃん|くん)?(?:です|だよ|だぜ|やで)(?:[！!。、\s]|$)/u,
      # English self-introduction: "My name is Leo" / "I am Leo"
      ~r/\b(?:my name is|i am|i'm)\s+([A-Z][a-z]{1,15})\b/i
    ]

    candidate =
      Enum.find_value(patterns, fn regex ->
        case Regex.run(regex, cleaned, capture: :all_but_first) do
          [raw_name | _] -> sanitize_candidate_name(raw_name)
          _ -> nil
        end
      end)

    if valid_person_name?(candidate, kitt_name), do: candidate, else: nil
  end

  def extract_self_intro_name(_, _), do: nil

  @doc """
  Extracts characteristic first-person pronouns and sentence-ending dialect/style markers.
  """
  def extract_style_markers(text) when is_binary(text) do
    pronouns =
      Enum.filter(@first_person_markers, fn p ->
        cond do
          p in ["俺", "僕", "私", "自分"] ->
            String.contains?(text, p)

          true ->
            # Hiragana pronouns require boundary/particle context so "ぼく" doesn't match inside unrelated words
            Regex.match?(~r/(?:\A|[、。！？!\?\s])#{Regex.escape(p)}(?:は|が|も|の|ね|、|\s|だよ)/u, text)
        end
      end)

    endings =
      Enum.filter(@ending_markers, fn e ->
        Regex.match?(~r/#{Regex.escape(e)}(?:[！!？\?。、\s]|\z)/u, text)
      end)

    Enum.uniq(pronouns ++ endings)
  end

  def extract_style_markers(_), do: []

  # --- Profile Matching (Neural Voiceprint + Acoustic F0/Style Fallback) ---

  defp match_existing_profile(%{voiceprint: vec} = obs, markers)
       when is_list(vec) and vec != [] do
    pg_vec = Pgvector.new(vec)

    candidates =
      from(p in SpeakerProfile,
        where: not is_nil(p.voiceprint),
        select: {p, cosine_distance(p.voiceprint, ^pg_vec)},
        order_by: cosine_distance(p.voiceprint, ^pg_vec),
        limit: 5
      )
      |> Repo.all()

    scored =
      candidates
      |> Enum.map(fn {profile, dist} ->
        cos_sim = max(0.0, 1.0 - (dist || 1.0))
        pitch_adj = pitch_compatibility_adjustment(obs[:pitch_hz_mean], profile)
        style_adj = style_overlap_bonus(markers, profile.style_markers || [])
        composite = cos_sim + pitch_adj + style_adj
        {profile, composite, cos_sim}
      end)
      |> Enum.sort_by(&elem(&1, 1), :desc)

    case scored do
      [{best, best_score, best_cos} | rest] ->
        second_score =
          case rest do
            [{_p2, s2, _c2} | _] -> s2
            [] -> 0.0
          end

        margin = best_score - second_score

        cond do
          best_score >= @high_voiceprint_threshold and best_cos >= 0.68 and
              margin >= @high_voiceprint_margin ->
            {:ok, best, :high, :voiceprint, best_cos}

          best_score >= @medium_voiceprint_threshold and best_cos >= 0.54 ->
            {:ok, best, :medium, :voiceprint, best_cos}

          true ->
            match_by_acoustics_and_style(obs, markers, only_without_voiceprint: true)
        end

      [] ->
        # No profiles have neural voiceprints yet -> try acoustic/style fallback
        match_by_acoustics_and_style(obs, markers)
    end
  end

  defp match_existing_profile(obs, markers) do
    match_by_acoustics_and_style(obs, markers)
  end

  defp match_by_acoustics_and_style(obs, markers, opts \\ []) do
    obs_pitch = obs[:pitch_hz_mean]
    obs_rate = obs[:speech_rate_cps]
    only_without_vp? = Keyword.get(opts, :only_without_voiceprint, false)

    if is_nil(obs_pitch) and markers == [] do
      :unknown
    else
      profiles =
        list_profiles()
        |> then(fn list ->
          if only_without_vp?, do: Enum.filter(list, &is_nil(&1.voiceprint)), else: list
        end)

      scored =
        profiles
        |> Enum.map(fn p ->
          p_sim = gaussian_pitch_similarity(obs_pitch, p.pitch_hz_mean, p.pitch_hz_std)
          r_sim = rate_similarity(obs_rate, p.speech_rate_cps)
          shared_markers = count_shared_markers(markers, p.style_markers || [])

          score =
            cond do
              not is_nil(p_sim) and shared_markers > 0 ->
                0.62 * p_sim + 0.13 * (r_sim || 0.7) + min(0.30, shared_markers * 0.18)

              not is_nil(p_sim) ->
                0.78 * p_sim + 0.10 * (r_sim || 0.5)

              shared_markers > 0 ->
                min(0.62, 0.36 + shared_markers * 0.18)

              true ->
                0.0
            end

          {p, score, p_sim, shared_markers}
        end)
        |> Enum.sort_by(&elem(&1, 1), :desc)

      case scored do
        [{best, best_score, p_sim, shared} | rest] ->
          second_score =
            case rest do
              [{_, s2, _, _} | _] -> s2
              [] -> 0.0
            end

          margin = best_score - second_score

          # Fallback never claims :high (to avoid misattributing children without neural voiceprints),
          # emitting :medium only when pitch+style (or distinct pitch band with clear margin) matches.
          distinct_match? =
            (best_score >= 0.68 and shared >= 1 and margin >= 0.08) or
              (not is_nil(p_sim) and p_sim >= 0.85 and best_score >= 0.72 and margin >= 0.15)

          if distinct_match? do
            {:ok, best, :medium, :acoustic_style, best_score}
          else
            :unknown
          end

        [] ->
          :unknown
      end
    end
  end

  # --- EMA Enrollment & Profile Adaptation ---

  defp enroll_or_adapt_profile(name, obs, markers, opts) do
    force_create? = Keyword.get(opts, :force_create, false)
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    has_voiced_audio? = is_list(obs[:voiceprint]) or is_number(obs[:pitch_hz_mean])

    case get_profile_by_name(name) do
      nil when force_create? ->
        attrs = %{
          name: name,
          voiceprint: obs[:voiceprint],
          pitch_hz_mean: obs[:pitch_hz_mean],
          pitch_hz_std: obs[:pitch_hz_std],
          speech_rate_cps: obs[:speech_rate_cps],
          style_markers: Enum.take(markers, @max_style_markers),
          sample_count: if(has_voiced_audio?, do: 1, else: 0),
          last_seen_at: now
        }

        case create_profile(attrs) do
          {:ok, created} -> created
          _ -> nil
        end

      nil ->
        nil

      %SpeakerProfile{is_locked: true} = locked ->
        _ = touch_last_seen(locked, now)
        locked

      %SpeakerProfile{} = existing ->
        upgrading_to_256d? = is_nil(existing.voiceprint) and is_list(obs[:voiceprint])
        prev_n = max(0, existing.sample_count || 0)

        next_n =
          cond do
            upgrading_to_256d? -> 1
            has_voiced_audio? -> prev_n + 1
            true -> prev_n
          end

        alpha = if upgrading_to_256d?, do: 0.3, else: 1.0 / min(max(1, next_n), 8)

        merged_vec = blend_voiceprints(existing.voiceprint, obs[:voiceprint], alpha)
        merged_pitch = ema_float(existing.pitch_hz_mean, obs[:pitch_hz_mean], alpha)
        merged_std = ema_float(existing.pitch_hz_std, obs[:pitch_hz_std], alpha)
        merged_rate = ema_float(existing.speech_rate_cps, obs[:speech_rate_cps], alpha)

        merged_markers =
          ((existing.style_markers || []) ++ markers)
          |> Enum.uniq()
          |> Enum.take(-@max_style_markers)

        case update_profile(existing, %{
               voiceprint: merged_vec,
               pitch_hz_mean: merged_pitch,
               pitch_hz_std: merged_std,
               speech_rate_cps: merged_rate,
               style_markers: merged_markers,
               sample_count: next_n,
               last_seen_at: now
             }) do
          {:ok, updated} -> updated
          _ -> existing
        end
    end
  end

  defp touch_last_seen(%SpeakerProfile{} = profile, now \\ nil) do
    ts = now || DateTime.utc_now() |> DateTime.truncate(:second)
    update_profile(profile, %{last_seen_at: ts})
  end

  defp blend_voiceprints(nil, new_vec, _alpha) when is_list(new_vec), do: new_vec
  defp blend_voiceprints(existing_pg, nil, _alpha), do: existing_pg

  defp blend_voiceprints(existing_pg, new_vec, alpha) when is_list(new_vec) do
    old_list = Pgvector.to_list(existing_pg)

    if length(old_list) == length(new_vec) do
      blended =
        Enum.zip_with(old_list, new_vec, fn old_v, new_v ->
          (1.0 - alpha) * old_v + alpha * new_v
        end)

      case VoiceprintClient.normalize_and_validate_vector(blended) do
        {:ok, norm_vec} -> norm_vec
        _ -> old_list
      end
    else
      new_vec
    end
  end

  defp ema_float(nil, new_val, _alpha) when is_number(new_val), do: Float.round(new_val * 1.0, 1)
  defp ema_float(old_val, nil, _alpha), do: old_val

  defp ema_float(old_val, new_val, alpha) when is_number(old_val) and is_number(new_val) do
    Float.round((1.0 - alpha) * old_val + alpha * new_val, 1)
  end

  defp pitch_compatibility_adjustment(obs_pitch, %SpeakerProfile{pitch_hz_mean: prof_pitch})
       when is_number(obs_pitch) and is_number(prof_pitch) do
    diff = abs(obs_pitch - prof_pitch)

    cond do
      diff <= 25.0 -> 0.04
      diff <= 55.0 -> 0.0
      diff >= 95.0 -> -0.18
      true -> -0.06
    end
  end

  defp pitch_compatibility_adjustment(_, _), do: 0.0

  defp gaussian_pitch_similarity(obs_pitch, prof_pitch, prof_std)
       when is_number(obs_pitch) and is_number(prof_pitch) do
    sigma = max(24.0, (prof_std || 20.0) * 1.6)
    z = (obs_pitch - prof_pitch) / sigma
    :math.exp(-0.5 * z * z)
  end

  defp gaussian_pitch_similarity(_, _, _), do: nil

  defp rate_similarity(obs_rate, prof_rate)
       when is_number(obs_rate) and is_number(prof_rate) do
    diff = abs(obs_rate - prof_rate)
    max(0.0, 1.0 - diff / 6.0)
  end

  defp rate_similarity(_, _), do: nil

  defp style_overlap_bonus(markers, prof_markers) do
    min(0.06, count_shared_markers(markers, prof_markers) * 0.03)
  end

  defp count_shared_markers(a, b) when is_list(a) and is_list(b) do
    set_b = MapSet.new(b)
    Enum.count(a, &MapSet.member?(set_b, &1))
  end

  defp enrich_speech_rate(obs, text) when is_map(obs) and is_binary(text) do
    char_len =
      text
      |> String.replace(~r/[\s、。！？!\?,.]/u, "")
      |> String.length()

    dur_ms = obs[:active_duration_ms] || obs[:voiced_duration_ms]

    if char_len >= 3 and is_integer(dur_ms) and dur_ms >= 400 do
      cps = Float.round(char_len / (dur_ms / 1000.0), 1)
      Map.put(obs, :speech_rate_cps, cps)
    else
      Map.put_new(obs, :speech_rate_cps, nil)
    end
  end

  defp maybe_wrap_voiceprint(attrs) do
    cond do
      is_list(attrs[:voiceprint]) ->
        Map.put(attrs, :voiceprint, Pgvector.new(attrs[:voiceprint]))

      is_list(attrs["voiceprint"]) ->
        Map.put(attrs, "voiceprint", Pgvector.new(attrs["voiceprint"]))

      true ->
        attrs
    end
  end

  defp clean_explicit_speaker(s) when is_binary(s) do
    trimmed = String.trim(s)
    if trimmed in ["", "user", "User"], do: nil, else: trimmed
  end

  defp clean_explicit_speaker(_), do: nil

  defp sanitize_candidate_name(raw) when is_binary(raw) do
    raw
    |> String.trim()
    |> String.replace_suffix("ちゃん", "")
    |> String.replace_suffix("くん", "")
    |> String.replace_suffix("さん", "")
    |> String.trim()
  end

  defp valid_person_name?(nil, _kitt_name), do: false
  defp valid_person_name?("", _kitt_name), do: false

  defp valid_person_name?(name, kitt_name) do
    len = String.length(name)

    len >= 2 and len <= 12 and
      not MapSet.member?(@non_name_predicates, name) and
      String.downcase(name) != String.downcase(kitt_name || "") and
      String.downcase(name) not in ["kitt", "キット", "user"]
  end
end
