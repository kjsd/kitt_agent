defmodule KittAgent.Requests.OpenAITTS do
  @moduledoc """
  OpenAI-compatible Text-to-Speech (TTS) client for `openai-tts-bridge`.
  Calls `POST /v1/audio/speech` per sentence chunk with `[mood]` tag control and SkyrimNet-style
  on-demand per-Kitt reference voice enrollment (`POST /v1/audio/voices` on HTTP 404
  `voice_not_found`), supporting real-time LLM streaming prefetch, WebSocket `talk_chunk`
  delivery, and canonical RIFF WAVE concatenation.
  User pronunciation dictionaries and engine-specific text normalizations are delegated
  centrally to `openai-tts-bridge`.
  """

  alias KittAgent.Datasets.{Kitt, Content}
  alias KittAgent.{Kitts, Events, Talks, StageLogger}
  alias KittAgent.Voice.TurnBarrier

  require Logger
  require Content

  @default_url "http://nina.local:8080/v1"
  @default_model "tts-1"
  @fallback_voice_rel_path "priv/audio/kitt.wav"
  @inter_chunk_silence_sec 0.1
  @prefetch_table :tts_chunk_prefetch
  # ~80ms @ 44.1kHz 16-bit mono (3,528 samples * 2 bytes; strictly 2-byte aligned)
  @pcm_subchunk_bytes 7_056
  @default_pcm_sample_rate 44_100

  @doc """
  Processes a Content item: splits message into sentence chunks, consumes prefetched or
  newly synthesized PCM/WAV chunks via `openai-tts-bridge`, streams `0x02` binary PCM
  frames (`v=2`) or `talk_chunk` events (`v=1`) to connected WebSocket clients, concatenates
  the final WAV to disk, and synchronizes `SystemActions` via `TurnBarrier`.
  """
  def process(%Content{} = content, %Kitt{} = kitt, speech_opts \\ []) do
    barrier = speech_opts[:turn_barrier]

    try do
      if TurnBarrier.aborted?(barrier) do
        {:error, :cancelled}
      else
        full_msg = content.message || ""
        est_total_ms = max(6_000, String.length(full_msg) * 200)
        KittAgent.Speakers.record_kitt_tts_utterance(kitt.id, full_msg, est_total_ms)

        chunks = prepare_chunks(full_msg)
        model = openai_tts_model()
        is_system_action = content.action == Content.action_system()

        StageLogger.tts_started("OpenAI TTS / #{model} (#{length(chunks)} chunk(s))")

        Logger.info(
          "TTS: Generating audio for Content #{content.id} (Model: #{model}, Chunks: #{length(chunks)}, Mood: #{inspect(content.mood)})..."
        )

        with {:ok, wav_binaries, pushed_any} <-
               synthesize_chunks(
                 chunks,
                 kitt,
                 content.mood,
                 true,
                 not is_system_action,
                 speech_opts
               ),
             {:ok, wav_binary} <- concat_wav_binaries(wav_binaries),
             {:ok, local_rel_path} <- save_audio(wav_binary, kitt),
             {:ok, %Content{} = updated_content} <-
               Events.update_content(
                 content,
                 %{audio_path: local_rel_path}
               ) do
          KittAgent.SystemActions.set_thinking(kitt.id, false)
          duration_sec = wav_duration_sec(wav_binary)

          if pushed_any do
            Talks.broadcast_ws(kitt.id, %{
              type: "talk_complete",
              id: updated_content.id,
              action: updated_content.action,
              message: updated_content.message,
              mood: updated_content.mood,
              audio_path: updated_content.audio_path
            })
          else
            Talks.enqueue_or_push(kitt.id, updated_content)
          end

          # Enqueue SystemAction if the simultaneous Speech x META barrier did not already fire it.
          if is_system_action do
            if TurnBarrier.claim_system_action_dispatch?(barrier) do
              KittAgent.SystemActions.Queue.enqueue(kitt.id, updated_content)
            end
          else
            if not pushed_any and KittAgent.SystemActions.queue_length(kitt.id) == 0 do
              KittAgent.SystemActions.enqueue_talk_led(kitt.id, duration_sec)
            end
          end

          updated_content
          |> Events.broadcast_change()

          StageLogger.tts_completed(duration_sec, is_system_action)
          Logger.info("TTS: Completed (#{duration_sec}s). Saved to #{local_rel_path}")
          {:ok, updated_content}
        else
          error ->
            KittAgent.SystemActions.set_thinking(kitt.id, false)
            Logger.error("TTS: Failed. Reason: #{inspect(error)}")
            Talks.broadcast_ws(kitt.id, %{type: "talk_complete", error: true})
            fallback_enqueue_system_action(content, kitt, barrier)
            {:error, error}
        end
      end
    rescue
      e ->
        KittAgent.SystemActions.set_thinking(kitt.id, false)
        Logger.error("TTS: Exception: #{inspect(e)}")
        Talks.broadcast_ws(kitt.id, %{type: "talk_complete", error: true})
        fallback_enqueue_system_action(content, kitt, barrier)
        {:error, e}
    catch
      :throw, :turn_aborted ->
        Logger.info("TTS: Aborted cleanly via cooperative TurnBarrier (kitt=#{kitt.id})")
        {:error, :cancelled}
    after
      TurnBarrier.finish(barrier)
    end
  end

  defp fallback_enqueue_system_action(%Content{} = content, %Kitt{} = kitt, barrier) do
    if content.action == Content.action_system() and
         TurnBarrier.claim_system_action_dispatch?(barrier) do
      Logger.warning("TTS: Enqueueing SystemAction despite TTS failure as a fallback.")
      KittAgent.SystemActions.Queue.enqueue(kitt.id, content)
    end
  end

  @doc """
  Formats input text for `openai-tts-bridge` using mood-only control.
  Strips stray inline bracket tags and Markdown formatting, leaving dictionary and
  engine-specific text normalization to `openai-tts-bridge`, and prefixes `[mood]`
  when `mood` is non-empty and not neutral/default.
  """
  def prepare_input_text(message, mood) do
    cleaned_text =
      (message || "")
      |> clean_text_for_tts()

    trimmed_mood = String.trim(mood || "")

    if trimmed_mood not in ["", "neutral", "normal", "default"] and cleaned_text != "" do
      "[#{trimmed_mood}] " <> cleaned_text
    else
      cleaned_text
    end
  end

  @doc """
  Splits text into individual sentence chunks by Japanese/English sentence-ending
  punctuation (`。`, `！`, `？`, `!`, `?`) and newlines, cleaning Markdown and inline tags
  while preserving natural punctuation (`…`, `〜`, etc.) for `openai-tts-bridge`.
  """
  def prepare_chunks(text) when is_binary(text) do
    chunks =
      text
      |> strip_stage_annotations()
      |> split_text()
      |> Enum.map(&clean_text_for_tts/1)
      |> Enum.filter(&speakable?/1)

    case chunks do
      [_ | _] ->
        chunks

      [] ->
        fallback = clean_text_for_tts(text)
        if speakable?(fallback), do: [fallback], else: []
    end
  end

  def prepare_chunks(_), do: []

  defp strip_stage_annotations(text) when is_binary(text) do
    text
    |> String.replace(~r/`{1,3}.*?`{1,3}/s, "")
    |> String.replace(~r/\[[a-zA-Z0-9_\-\s:!]+\]/, "")
    |> String.replace(~r/【.*?】/s, "")
    |> String.replace(~r/（.*?）|\(.*?\)/s, "")
  end

  @doc """
  Splits text into sentences while keeping terminal punctuation attached to each sentence.
  """
  def split_text(text) when is_binary(text) do
    Regex.split(~r/([。！？!?]+|\r?\n+)/u, text, include_captures: true, trim: true)
    |> Enum.reduce([], fn part, acc ->
      if Regex.match?(~r/^([。！？!?]+|\r?\n+)$/u, part) do
        punct = String.trim(part)

        case acc do
          [current | rest] when punct != "" -> [current <> punct | rest]
          _ -> acc
        end
      else
        trimmed = String.trim(part)
        if trimmed != "", do: [trimmed | acc], else: acc
      end
    end)
    |> Enum.reverse()
  end

  @doc """
  Cleans Markdown, inline bracket emotion tags, parenthetical remarks, and emojis
  while keeping natural text and punctuation intact for `openai-tts-bridge`.
  """
  def clean_text_for_tts(text) do
    (text || "")
    # Remove Markdown bold/italic
    |> String.replace(~r/[\*\_]{1,3}/, "")
    # Remove code blocks
    |> String.replace(~r/`{1,3}.*?`{1,3}/s, "")
    # Strip inline bracket tags (e.g. [laughter], [sigh], [whisper])
    |> String.replace(~r/\[[a-zA-Z0-9_\-\s]+\]/, "")
    # Remove Japanese bracket tags (e.g. 【笑い】)
    |> String.replace(~r/【.*?】/, "")
    # Remove parenthetical stage remarks
    |> String.replace(~r/（.*?）|\(.*?\)/, "")
    # Remove emojis and control symbols while preserving ASCII, Japanese, punctuation, ellipses, and wave dashes
    |> String.replace(~r/[^\x00-\x7F\p{Hiragana}\p{Katakana}\p{Han}、。！？ー…〜～・\n]/u, "")
    # Collapse multiple whitespace
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
  end

  defp speakable?(text) when is_binary(text) do
    String.match?(text, ~r/[\p{Hiragana}\p{Katakana}\p{Han}a-zA-Z0-9]/u)
  end

  @doc """
  Extracts `mood` and any already-completed sentence chunks from an in-progress
  streaming LLM JSON string so TTS synthesis can begin while the LLM is still
  generating subsequent sentences or `parameter` (MicroPython code).
  """
  def extract_ready_tts_chunks(partial_json) when is_binary(partial_json) do
    with [_, mood] <- Regex.run(~r/"mood"\s*:\s*"([^"\\]+)"/, partial_json) do
      cond do
        # Case A: "message" field has a complete closing quote
        match = Regex.run(~r/"message"\s*:\s*"((?:\\.|[^"\\])*)"/s, partial_json) ->
          [_, raw_escaped] = match

          with {:ok, full_message} <- Jason.decode("\"#{raw_escaped}\""),
               [_ | _] = chunks <- prepare_chunks(full_message) do
            {:ok, mood, chunks}
          else
            _ -> :incomplete
          end

        # Case B: "message" field is still streaming; any sentence before the last chunk is complete
        match = Regex.run(~r/"message"\s*:\s*"((?:\\.|[^"\\])*)/s, partial_json) ->
          [_, raw_partial] = match

          with {:ok, partial_message} <- Jason.decode("\"#{raw_partial}\""),
               false <- String.contains?(partial_message, "`"),
               chunks when length(chunks) >= 2 <- prepare_chunks(partial_message),
               [_ | _] = completed_chunks <- Enum.drop(chunks, -1) do
            {:ok, mood, completed_chunks}
          else
            _ -> :incomplete
          end

        true ->
          :incomplete
      end
    else
      _ -> :incomplete
    end
  end

  def extract_ready_tts_chunks(_), do: :incomplete

  @doc """
  Starts background synthesis for completed sentence chunks in strict sequential order
  while the LLM is still streaming the remainder of the response.
  Uses 0-based chunk index in the ETS key (`{kitt.id, mood_key, idx, chunk}`) so repeated
  phrases in the same reply (e.g. `["はい！", "了解です。", "はい！"]`) never collide.
  """
  def prefetch_chunks_async(kitt, mood, chunks, speech_opts \\ [])

  def prefetch_chunks_async(%Kitt{} = kitt, mood, chunks, speech_opts)
      when is_binary(mood) and is_list(chunks) and chunks != [] do
    Enum.each(chunks, fn chunk ->
      if is_binary(chunk) do
        KittAgent.Speakers.record_kitt_tts_utterance(
          kitt.id,
          chunk,
          max(6_000, String.length(chunk) * 200)
        )
      end
    end)

    table = ensure_prefetch_table()
    now = System.monotonic_time(:millisecond)
    mood_key = normalize_mood_key(mood)
    barrier = speech_opts[:turn_barrier]

    chunks_with_keys =
      chunks
      |> Enum.with_index()
      |> Enum.map(fn {chunk, idx} ->
        {chunk, idx, build_prefetch_key(kitt.id, barrier, mood_key, idx, chunk)}
      end)

    new_items =
      Enum.filter(chunks_with_keys, fn {_chunk, _idx, key} ->
        :ets.insert_new(table, {key, :in_progress, now})
      end)

    if new_items != [] do
      {voice, speaker_audio_path} = resolve_speaker(kitt)
      model = openai_tts_model()
      callers = [self() | Process.get(:"$callers", [])]

      Task.start(fn ->
        Process.put(:"$callers", callers)

        try do
          Enum.each(new_items, fn {chunk, idx, key} ->
            if TurnBarrier.aborted?(barrier) do
              throw(:turn_aborted)
            end

            prev_key =
              if idx > 0 do
                elem(Enum.at(chunks_with_keys, idx - 1), 2)
              else
                nil
              end

            wait_for_prev_key(table, prev_key, System.monotonic_time(:millisecond) + 60_000)

            if TurnBarrier.aborted?(barrier) do
              throw(:turn_aborted)
            end

            Logger.info("TTS Prefetch: Synthesizing early chunk [#{idx + 1}]: #{inspect(chunk)}")
            input_text = prepare_input_text(chunk, mood)

            use_pcm_v2? =
              Talks.ws_v2_connected?(kitt.id) or speech_opts[:force_pcm_stream] == true

            if use_pcm_v2? do
              case stream_speech_pcm(
                     input_text,
                     voice,
                     model,
                     speaker_audio_path,
                     kitt,
                     mood,
                     chunk,
                     idx,
                     speech_opts
                   ) do
                {:ok, wav_binary, pushed_v2?} ->
                  pushed_v1? =
                    if Talks.ws_v1_connected?(kitt.id) do
                      maybe_push_chunk_ws(wav_binary, kitt, mood, chunk, idx, false)
                    else
                      false
                    end

                  :ets.insert(
                    table,
                    {key, {:done, {:ok, wav_binary, pushed_v2? or pushed_v1?, pushed_v2?}},
                     System.monotonic_time(:millisecond)}
                  )

                {:error, reason} ->
                  Logger.warning(
                    "TTS Prefetch (PCM v2): Early chunk failed (will retry synchronously): #{inspect(reason)}"
                  )

                  :ets.delete(table, key)
              end
            else
              case call_speech_api(input_text, voice, model, speaker_audio_path, speech_opts) do
                {:ok, wav_binary} ->
                  pushed? = maybe_push_chunk_ws(wav_binary, kitt, mood, chunk, idx, false)

                  :ets.insert(
                    table,
                    {key, {:done, {:ok, wav_binary, pushed?, false}},
                     System.monotonic_time(:millisecond)}
                  )

                {:error, reason} ->
                  Logger.warning(
                    "TTS Prefetch: Early chunk failed (will retry synchronously): #{inspect(reason)}"
                  )

                  :ets.delete(table, key)
              end
            end
          end)
        catch
          :throw, :turn_aborted ->
            Enum.each(new_items, fn {_c, _i, k} -> :ets.delete(table, k) end)
        end
      end)
    end

    :ok
  end

  def prefetch_chunks_async(_, _, _, _), do: :ok

  defp build_prefetch_key(kitt_id, %TurnBarrier{turn_id: turn_id}, mood_key, idx, chunk) do
    {kitt_id, turn_id, mood_key, idx, chunk}
  end

  defp build_prefetch_key(kitt_id, _barrier, mood_key, idx, chunk) do
    {kitt_id, mood_key, idx, chunk}
  end

  @doc """
  Stores a pre-synthesized WAV binary into the prefetch cache (also used by unit tests).
  Supports both indexed (`put_prefetched_chunk/5`) and unindexed (`put_prefetched_chunk/4`) keys.
  """
  def put_prefetched_chunk(kitt_id, mood, idx, chunk, wav_binary)
      when is_integer(idx) and idx >= 0 and is_binary(wav_binary) do
    table = ensure_prefetch_table()
    key = {kitt_id, normalize_mood_key(mood), idx, chunk}

    :ets.insert(
      table,
      {key, {:done, {:ok, wav_binary, false}}, System.monotonic_time(:millisecond)}
    )

    :ok
  end

  def put_prefetched_chunk(kitt_id, mood, chunk, wav_binary) when is_binary(wav_binary) do
    table = ensure_prefetch_table()
    key = {kitt_id, normalize_mood_key(mood), chunk}

    :ets.insert(
      table,
      {key, {:done, {:ok, wav_binary, false}}, System.monotonic_time(:millisecond)}
    )

    :ok
  end

  @doc """
  Synthesizes (or consumes prefetched) sentence chunks in order, optionally streaming
  `talk_chunk` events over WebSocket and enqueueing per-chunk `talk_led` actions.
  Individual chunk synthesis errors are logged and skipped so remaining sentences still play;
  returns `{:error, ...}` only when zero chunks succeed.
  """
  def synthesize_chunks(
        chunks,
        kitt,
        mood,
        stream_ws? \\ false,
        talk_led? \\ false,
        speech_opts \\ []
      )

  def synthesize_chunks([], _kitt, _mood, _stream_ws?, _talk_led?, _speech_opts) do
    {:error, "No speakable text chunks"}
  end

  def synthesize_chunks(chunks, %Kitt{} = kitt, mood, stream_ws?, talk_led?, speech_opts) do
    table = ensure_prefetch_table()
    mood_key = normalize_mood_key(mood)
    barrier = speech_opts[:turn_barrier]
    total = length(chunks)

    turn_keys =
      if barrier do
        chunks
        |> Enum.with_index()
        |> Enum.map(fn {chunk, idx0} ->
          build_prefetch_key(kitt.id, barrier, mood_key, idx0, chunk)
        end)
      else
        []
      end

    indexed_keys =
      chunks
      |> Enum.with_index()
      |> Enum.map(fn {chunk, idx0} -> {kitt.id, mood_key, idx0, chunk} end)

    legacy_keys = Enum.map(chunks, &{kitt.id, mood_key, &1})

    {voice, speaker_audio_path} = resolve_speaker(kitt)
    model = openai_tts_model()

    {rev_binaries, pushed_any, last_error} =
      chunks
      |> Enum.with_index(1)
      |> Enum.reduce({[], false, nil}, fn {chunk, idx}, {acc, pushed_acc, err_acc} ->
        if TurnBarrier.aborted?(barrier) do
          throw(:turn_aborted)
        end

        idx0 = idx - 1

        candidate_keys =
          if(barrier, do: [build_prefetch_key(kitt.id, barrier, mood_key, idx0, chunk)], else: []) ++
            [{kitt.id, mood_key, idx0, chunk}, {kitt.id, mood_key, chunk}]

        is_last = idx == total
        deadline = System.monotonic_time(:millisecond) + 60_000
        prefetch_hit = await_any_prefetch_key(table, candidate_keys, deadline)

        case prefetch_hit do
          {:ok, wav_binary, true, via_v2?} ->
            Logger.info(
              "TTS: Using prefetched & WS-pushed chunk [#{idx}/#{total}]: #{inspect(chunk)}"
            )

            KittAgent.SystemActions.set_thinking(kitt.id, false)

            if talk_led? and not (via_v2? and not is_nil(barrier)) do
              KittAgent.SystemActions.enqueue_talk_led(kitt.id, wav_duration_sec(wav_binary))
            end

            {[wav_binary | acc], true, err_acc}

          {:ok, wav_binary, false, _via_v2?} ->
            Logger.info("TTS: Using prefetched chunk [#{idx}/#{total}]: #{inspect(chunk)}")

            pushed_now =
              if stream_ws? do
                push_existing_wav_ws(wav_binary, kitt, mood, chunk, idx0, is_last, barrier)
              else
                false
              end

            if pushed_now and talk_led? and
                 not (Talks.ws_v2_connected?(kitt.id) and not is_nil(barrier)) do
              KittAgent.SystemActions.enqueue_talk_led(kitt.id, wav_duration_sec(wav_binary))
            end

            {[wav_binary | acc], pushed_acc or pushed_now, err_acc}

          :miss ->
            Logger.info("TTS: Generating chunk [#{idx}/#{total}]: #{inspect(chunk)}")
            input_text = prepare_input_text(chunk, mood)

            use_pcm_v2? =
              stream_ws? and
                (Talks.ws_v2_connected?(kitt.id) or speech_opts[:force_pcm_stream] == true)

            if use_pcm_v2? do
              case stream_speech_pcm(
                     input_text,
                     voice,
                     model,
                     speaker_audio_path,
                     kitt,
                     mood,
                     chunk,
                     idx0,
                     speech_opts
                   ) do
                {:ok, wav_binary, pushed_v2?} ->
                  pushed_v1? =
                    if Talks.ws_v1_connected?(kitt.id) do
                      maybe_push_chunk_ws(wav_binary, kitt, mood, chunk, idx0, is_last)
                    else
                      false
                    end

                  pushed_now = pushed_v2? or pushed_v1?

                  if pushed_now and talk_led? and is_nil(barrier) do
                    KittAgent.SystemActions.enqueue_talk_led(
                      kitt.id,
                      wav_duration_sec(wav_binary)
                    )
                  end

                  {[wav_binary | acc], pushed_acc or pushed_now, err_acc}

                {:error, reason} ->
                  err_msg = "Chunk #{idx}/#{total} failed: #{inspect(reason)}"
                  Logger.warning("TTS: #{err_msg} (continuing remaining chunks)")
                  {acc, pushed_acc, err_msg}
              end
            else
              case call_speech_api(input_text, voice, model, speaker_audio_path, speech_opts) do
                {:ok, wav_binary} ->
                  pushed_now =
                    if stream_ws? do
                      maybe_push_chunk_ws(wav_binary, kitt, mood, chunk, idx0, is_last)
                    else
                      false
                    end

                  if pushed_now and talk_led? do
                    KittAgent.SystemActions.enqueue_talk_led(
                      kitt.id,
                      wav_duration_sec(wav_binary)
                    )
                  end

                  {[wav_binary | acc], pushed_acc or pushed_now, err_acc}

                {:error, reason} ->
                  err_msg = "Chunk #{idx}/#{total} failed: #{inspect(reason)}"
                  Logger.warning("TTS: #{err_msg} (continuing remaining chunks)")
                  {acc, pushed_acc, err_msg}
              end
            end
        end
      end)

    Enum.each(turn_keys ++ indexed_keys ++ legacy_keys, &:ets.delete(table, &1))

    case rev_binaries do
      [_ | _] -> {:ok, Enum.reverse(rev_binaries), pushed_any}
      [] -> {:error, last_error || "All TTS chunks failed"}
    end
  end

  defp await_any_prefetch_key(_table, [], _deadline), do: :miss

  defp await_any_prefetch_key(table, [key | rest], deadline) do
    case await_prefetch_entry(table, key, deadline) do
      {:ok, _, _, _} = hit ->
        :ets.delete(table, key)
        hit

      :miss ->
        await_any_prefetch_key(table, rest, deadline)
    end
  end

  defp push_existing_wav_ws(
         wav_binary,
         %Kitt{} = kitt,
         mood,
         chunk_text,
         chunk_idx,
         is_last,
         barrier
       ) do
    pushed_v2? =
      if Talks.ws_v2_connected?(kitt.id) do
        push_wav_as_pcm_slices(wav_binary, kitt.id, mood, chunk_text, chunk_idx, barrier)
      else
        false
      end

    pushed_v1? =
      if Talks.ws_v1_connected?(kitt.id) do
        maybe_push_chunk_ws(wav_binary, kitt, mood, chunk_text, chunk_idx, is_last)
      else
        false
      end

    pushed_v2? or pushed_v1?
  end

  @doc """
  Resolves `{voice_id, reference_audio_path}` for a Kitt.
  When the Kitt's reference audio file exists on disk, derives a collision-free
  content-addressed voice ID (`"kitt-<stem>-<sha12>"`) so multiple Kitts with identical
  filenames (or updated recordings) never overwrite each other on `openai-tts-bridge`.
  When a Kitt has no registered reference audio, falls back to bundled `priv/audio/kitt.wav`.
  """
  def resolve_speaker(%Kitt{id: id, audio_path: audio_path} = kitt)
      when is_binary(audio_path) and audio_path != "" do
    stem =
      audio_path
      |> Path.basename(Path.extname(audio_path))
      |> sanitize_voice_stem()

    with true <- is_binary(id) and id != "",
         path when is_binary(path) <- Kitts.resource_audio(kitt),
         true <- File.regular?(path),
         {:ok, binary} when byte_size(binary) > 0 <- File.read(path) do
      hash12 =
        :crypto.hash(:sha256, binary)
        |> Base.encode16(case: :lower)
        |> binary_part(0, 12)

      {"kitt-#{stem}-#{hash12}", path}
    else
      _ -> default_kitt_speaker()
    end
  end

  def resolve_speaker(_kitt) do
    default_kitt_speaker()
  end

  @doc """
  Returns the absolute path to the bundled fallback `priv/audio/kitt.wav` reference audio.
  """
  def default_reference_audio_path do
    app_priv = Application.app_dir(:kitt_agent, @fallback_voice_rel_path)

    cond do
      File.regular?(app_priv) ->
        app_priv

      File.regular?(Path.expand(@fallback_voice_rel_path)) ->
        Path.expand(@fallback_voice_rel_path)

      true ->
        nil
    end
  end

  defp default_kitt_speaker do
    case :persistent_term.get({__MODULE__, :default_kitt_speaker}, nil) do
      {voice_id, path} = cached when is_binary(voice_id) and is_binary(path) ->
        if File.regular?(path), do: cached, else: load_and_memoize_default_speaker()

      _ ->
        load_and_memoize_default_speaker()
    end
  end

  defp load_and_memoize_default_speaker do
    with path when is_binary(path) <- default_reference_audio_path(),
         {:ok, binary} when byte_size(binary) > 0 <- File.read(path) do
      hash12 =
        :crypto.hash(:sha256, binary)
        |> Base.encode16(case: :lower)
        |> binary_part(0, 12)

      result = {"kitt-default-#{hash12}", path}
      :persistent_term.put({__MODULE__, :default_kitt_speaker}, result)
      result
    else
      _ -> {"kitt", nil}
    end
  end

  defp sanitize_voice_stem(stem) do
    cleaned =
      stem
      |> String.replace(~r/[^a-zA-Z0-9_-]/u, "_")
      |> String.trim("_")

    if cleaned == "", do: "voice", else: cleaned
  end

  @doc """
  Resolves speaker voice ID for a Kitt.
  """
  def resolve_voice(%Kitt{} = kitt) do
    elem(resolve_speaker(kitt), 0)
  end

  def resolve_voice(_), do: elem(resolve_speaker(nil), 0)

  @doc """
  Loads the Kitt's uploaded reference audio file (if exists) and returns base64-encoded string.
  Returns nil if no audio file is registered or found.
  """
  def load_speaker_audio_base64(%Kitt{} = kitt) do
    with path when is_binary(path) <- Kitts.resource_audio(kitt),
         true <- File.exists?(path),
         {:ok, binary} <- File.read(path) do
      Base.encode64(binary)
    else
      _ -> nil
    end
  end

  def load_speaker_audio_base64(_), do: nil

  @doc """
  Sends request to OpenAI-compatible `POST /v1/audio/speech` endpoint using SkyrimNet-style
  on-demand voice enrollment.
  - Sends lightweight JSON (`model`, `input`, `voice`, `response_format`) without per-chunk base64.
  - On HTTP 404 `voice_not_found`, automatically uploads `speaker_audio_path` once via
    `POST /v1/audio/voices` and retries synthesis (or falls back to `"default"` if the Kitt
    has no local reference audio file).
  """
  def call_speech_api(input_text, voice, model, speaker_audio_path \\ nil, opts \\ []) do
    base_url = (opts[:base_url] || openai_tts_url()) |> String.trim_trailing("/")
    req_opts = opts[:req_options] || []
    url = "#{base_url}/audio/speech"

    payload = %{
      "model" => model,
      "input" => input_text,
      "voice" => voice,
      "response_format" => "wav"
    }

    case post_speech_json(url, payload, req_opts) do
      {:ok, %{status: 200, body: wav_binary}}
      when is_binary(wav_binary) and byte_size(wav_binary) > 0 ->
        {:ok, wav_binary}

      {:ok, %{status: 404, body: body}} ->
        cond do
          voice_not_found?(body) and is_binary(speaker_audio_path) and
              File.regular?(speaker_audio_path) ->
            Logger.info(
              "TTS: Voice '#{voice}' not enrolled on bridge; uploading #{Path.basename(speaker_audio_path)} via POST #{base_url}/audio/voices..."
            )

            with :ok <- enroll_speaker_voice(base_url, voice, speaker_audio_path, req_opts),
                 {:ok, %{status: 200, body: retry_wav}}
                 when is_binary(retry_wav) and byte_size(retry_wav) > 0 <-
                   post_speech_json(url, payload, req_opts) do
              {:ok, retry_wav}
            else
              {:ok, %{status: status, body: err_body}} ->
                {:error,
                 "Retry after voice enrollment returned HTTP #{status}: #{inspect(err_body)}"}

              {:error, reason} ->
                {:error, reason}
            end

          voice_not_found?(body) and is_nil(speaker_audio_path) and voice != "default" ->
            Logger.info(
              "TTS: Voice '#{voice}' not enrolled and Kitt has no reference audio; falling back to 'default'"
            )

            fallback_payload = Map.put(payload, "voice", "default")

            case post_speech_json(url, fallback_payload, req_opts) do
              {:ok, %{status: 200, body: retry_wav}}
              when is_binary(retry_wav) and byte_size(retry_wav) > 0 ->
                {:ok, retry_wav}

              {:ok, %{status: status, body: err_body}} ->
                {:error, "API returned HTTP #{status}: #{inspect(err_body)}"}

              {:error, reason} ->
                {:error, "Request failed: #{inspect(reason)}"}
            end

          true ->
            {:error, "API returned HTTP 404: #{inspect(body)}"}
        end

      {:ok, %{status: status, body: body}} ->
        {:error, "API returned HTTP #{status}: #{inspect(body)}"}

      {:error, reason} ->
        {:error, "Request failed: #{inspect(reason)}"}
    end
  end

  defp post_speech_json(url, payload, req_opts) do
    headers = [{"content-type", "application/json"}]
    lan_opts = lan_req_opts(url, req_opts)

    Req.post(
      url,
      Keyword.merge(
        [json: payload, headers: headers, receive_timeout: 45_000] ++ lan_opts,
        req_opts
      )
    )
  end

  defp lan_req_opts(url, req_opts) do
    if Keyword.has_key?(req_opts, :plug) or Keyword.has_key?(req_opts, :connect_options) do
      []
    else
      case KittAgent.ContextCache.lan_connect_options(url) do
        [] -> []
        conn_opts -> [connect_options: conn_opts]
      end
    end
  end

  defp voice_not_found?(%{"error" => %{"code" => "voice_not_found"}}), do: true

  defp voice_not_found?(body) when is_binary(body) do
    String.contains?(body, "voice_not_found")
  end

  defp voice_not_found?(_), do: false

  defp enroll_speaker_voice(base_url, voice, speaker_audio_path, req_opts) do
    case File.read(speaker_audio_path) do
      {:ok, wav_bytes} when byte_size(wav_bytes) > 0 ->
        voices_url = "#{base_url}/audio/voices"

        multipart = [
          voice_id: voice,
          title: voice,
          ref_audio: {wav_bytes, filename: "#{voice}.wav", content_type: "audio/wav"}
        ]

        case Req.post(
               voices_url,
               Keyword.merge(
                 [form_multipart: multipart, receive_timeout: 30_000] ++
                   lan_req_opts(voices_url, req_opts),
                 req_opts
               )
             ) do
          {:ok, %{status: status}} when status in [200, 201, 409] ->
            Logger.info("TTS: Enrolled Kitt reference voice '#{voice}' at #{voices_url}")
            :ok

          {:ok, %{status: status, body: body}} ->
            {:error, "Voice upload returned HTTP #{status}: #{inspect(body)}"}

          {:error, reason} ->
            {:error, "Voice upload failed: #{inspect(reason)}"}
        end

      {:error, reason} ->
        {:error, "Failed to read speaker audio #{speaker_audio_path}: #{inspect(reason)}"}
    end
  end

  @doc """
  Computes audio duration in seconds from a RIFF WAVE binary using the `fmt ` chunk's
  `byte_rate` (supporting 24kHz Irodori-TTS, 44.1kHz Zonos, and any PCM format).
  """
  def wav_duration_sec(wav_binary) when is_binary(wav_binary) do
    {data_bytes, byte_rate} =
      case parse_wav_chunks(wav_binary) do
        {:ok,
         <<_fmt::unsigned-little-16, _ch::unsigned-little-16, _sr::unsigned-little-32,
           rate::unsigned-little-32, _::binary>>, data_body}
        when rate > 0 ->
          {byte_size(data_body), rate}

        _ ->
          rate =
            case wav_binary do
              <<"RIFF", _::binary-size(24), r::unsigned-little-32, _::binary>> when r > 0 -> r
              _ -> 48_000
            end

          {max(byte_size(wav_binary) - 44, 0), rate}
      end

    data_bytes
    |> Kernel./(byte_rate)
    |> Float.round(1)
    |> max(1.0)
  end

  @doc """
  Concatenates one or more RIFF WAVE binaries into a single canonical RIFF WAVE binary,
  inserting a short natural pause (`#{@inter_chunk_silence_sec}s` of digital silence)
  between sentence chunks.
  """
  def concat_wav_binaries([single_wav]) when is_binary(single_wav) do
    case parse_wav_chunks(single_wav) do
      {:ok, fmt_body, data_body} ->
        {:ok, build_wav_binary(fmt_body, data_body)}

      {:error, _} ->
        {:ok, single_wav}
    end
  end

  def concat_wav_binaries([_ | _] = wav_binaries) do
    parsed =
      Enum.reduce_while(wav_binaries, {:ok, nil, []}, fn wav, {:ok, first_fmt, data_acc} ->
        case parse_wav_chunks(wav) do
          {:ok, fmt_body, data_body} ->
            {:cont, {:ok, first_fmt || fmt_body, [data_body | data_acc]}}

          {:error, reason} ->
            {:halt, {:error, reason}}
        end
      end)

    case parsed do
      {:ok, fmt_body, rev_data_chunks} when is_binary(fmt_body) ->
        silence = build_silence_bytes(fmt_body, @inter_chunk_silence_sec)

        combined_data =
          rev_data_chunks
          |> Enum.reverse()
          |> Enum.intersperse(silence)
          |> IO.iodata_to_binary()

        {:ok, build_wav_binary(fmt_body, combined_data)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def concat_wav_binaries([]), do: {:error, "No audio chunks generated"}

  @doc """
  Checks connection to the configured OpenAI TTS Bridge server by calling `/models` or `/health`.
  """
  def check_connection(url) do
    clean_url = String.trim_trailing(url || "", "/")
    models_url = "#{clean_url}/models"
    lan_opts = KittAgent.ContextCache.lan_connect_options(models_url)

    case Req.get(models_url, connect_options: lan_opts, receive_timeout: 5_000) do
      {:ok, %{status: 200}} ->
        {:ok, "Connection successful (OpenAI API models endpoint verified)"}

      {:ok, %{status: status}} ->
        health_url = "#{clean_url}/health"

        case Req.get(health_url, connect_options: lan_opts, receive_timeout: 5_000) do
          {:ok, %{status: 200}} -> {:ok, "Connection successful"}
          _ -> {:error, "Connection failed. Status: #{status}"}
        end

      {:error, exception} ->
        {:error, "Connection failed. Error: #{inspect(exception)}"}
    end
  end

  def openai_tts_url() do
    case KittAgent.Configs.get_config("openai_tts_url", @default_url) do
      val when is_binary(val) and val != "" -> val
      _ -> @default_url
    end
  end

  def openai_tts_model() do
    case KittAgent.Configs.get_config("openai_tts_model", @default_model) do
      val when is_binary(val) and val != "" -> val
      _ -> @default_model
    end
  end

  @doc """
  Derives the `openai-tts-bridge` Web UI root URL from the configured `/v1` API base URL
  (e.g. `"http://nina.local:8080/v1"` -> `"http://nina.local:8080"`).
  """
  def bridge_ui_url(api_url \\ nil) do
    raw =
      case api_url do
        val when is_binary(val) and val != "" -> val
        _ -> openai_tts_url()
      end

    raw
    |> String.trim()
    |> String.trim_trailing("/")
    |> String.replace_suffix("/v1", "")
  end

  @doc """
  Streams `POST /v1/audio/speech` with `"response_format" => "pcm"` (`audio/pcm` `s16le`),
  pushing ~80ms (`7,056-byte`) binary `0x02` frames directly to `v=2` WebSocket clients with
  zero temporary disk files while assembling an in-memory RIFF WAVE binary for DB persistence.
  """
  def stream_speech_pcm(
        input_text,
        voice,
        model,
        speaker_audio_path,
        %Kitt{} = kitt,
        mood,
        chunk_text,
        chunk_idx,
        opts \\ []
      ) do
    base_url = (opts[:base_url] || openai_tts_url()) |> String.trim_trailing("/")
    req_opts = opts[:req_options] || []
    barrier = opts[:turn_barrier]
    url = "#{base_url}/audio/speech"

    payload = %{
      "model" => model,
      "input" => input_text,
      "voice" => voice,
      "response_format" => "pcm"
    }

    case do_stream_speech_pcm(
           url,
           payload,
           req_opts,
           kitt.id,
           mood,
           chunk_text,
           chunk_idx,
           barrier
         ) do
      {:ok, wav_binary, pushed_any} ->
        {:ok, wav_binary, pushed_any}

      {:error_404, err_body} ->
        cond do
          voice_not_found?(err_body) and is_binary(speaker_audio_path) and
              File.regular?(speaker_audio_path) ->
            Logger.info(
              "TTS (PCM): Voice '#{voice}' not enrolled on bridge; uploading #{Path.basename(speaker_audio_path)}..."
            )

            with :ok <- enroll_speaker_voice(base_url, voice, speaker_audio_path, req_opts) do
              case do_stream_speech_pcm(
                     url,
                     payload,
                     req_opts,
                     kitt.id,
                     mood,
                     chunk_text,
                     chunk_idx,
                     barrier
                   ) do
                {:ok, wav_binary, pushed_any} ->
                  {:ok, wav_binary, pushed_any}

                {:error_404, b} ->
                  {:error, "Retry after voice enrollment returned 404: #{inspect(b)}"}

                {:error, reason} ->
                  {:error, reason}
              end
            end

          voice_not_found?(err_body) and is_nil(speaker_audio_path) and voice != "default" ->
            fallback_payload = Map.put(payload, "voice", "default")

            case do_stream_speech_pcm(
                   url,
                   fallback_payload,
                   req_opts,
                   kitt.id,
                   mood,
                   chunk_text,
                   chunk_idx,
                   barrier
                 ) do
              {:ok, wav_binary, pushed_any} -> {:ok, wav_binary, pushed_any}
              {:error_404, b} -> {:error, "API returned HTTP 404: #{inspect(b)}"}
              {:error, reason} -> {:error, reason}
            end

          true ->
            {:error, "API returned HTTP 404: #{inspect(err_body)}"}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp do_stream_speech_pcm(url, payload, req_opts, kitt_id, mood, chunk_text, chunk_idx, barrier) do
    init_state = %{
      mode: :undecided,
      sample_rate: @default_pcm_sample_rate,
      carry_buf: <<>>,
      pcm_rev: [],
      wav_rev: [],
      err_rev: [],
      sub_idx: 0,
      pushed_any: false
    }

    into_fun = fn {:data, data}, {req, resp} ->
      if TurnBarrier.aborted?(barrier) do
        throw(:turn_aborted)
      end

      st = Map.get(resp.private, :pcm_stream, init_state)

      if resp.status == 200 do
        st =
          if st.mode == :undecided do
            ctype = Req.Response.get_header(resp, "content-type") |> List.first() || ""
            sr = parse_sample_rate_header(Req.Response.get_header(resp, "x-audio-sample-rate"))

            mode =
              if String.contains?(String.downcase(ctype), "wav") or
                   String.starts_with?(data, "RIFF") do
                :wav_fallback
              else
                :pcm
              end

            %{st | mode: mode, sample_rate: sr}
          else
            st
          end

        next_st =
          case st.mode do
            :wav_fallback ->
              %{st | wav_rev: [data | st.wav_rev]}

            :pcm ->
              combined = st.carry_buf <> data

              {sub_idx, pushed_any, rem_carry} =
                emit_pcm_subchunks(
                  combined,
                  st.sub_idx,
                  st.pushed_any,
                  kitt_id,
                  mood,
                  chunk_text,
                  chunk_idx,
                  st.sample_rate,
                  barrier
                )

              %{
                st
                | carry_buf: rem_carry,
                  pcm_rev: [data | st.pcm_rev],
                  sub_idx: sub_idx,
                  pushed_any: pushed_any
              }
          end

        {:cont, {req, Req.Response.put_private(resp, :pcm_stream, next_st)}}
      else
        {:cont,
         {req, Req.Response.put_private(resp, :pcm_stream, %{st | err_rev: [data | st.err_rev]})}}
      end
    end

    headers = [{"content-type", "application/json"}]
    lan_opts = lan_req_opts(url, req_opts)

    merged_opts =
      Keyword.merge(
        [json: payload, into: into_fun, headers: headers, receive_timeout: 45_000] ++ lan_opts,
        req_opts
      )

    case Req.post(url, merged_opts) do
      {:ok, %{status: 200} = resp} ->
        st = Map.get(resp.private, :pcm_stream, init_state)

        cond do
          st.mode == :pcm ->
            even_rem = byte_size(st.carry_buf) - rem(byte_size(st.carry_buf), 2)

            pushed_final =
              if even_rem > 0 do
                tail_slice = binary_part(st.carry_buf, 0, even_rem)

                if st.sub_idx == 0 do
                  TurnBarrier.on_subchunk_zero(
                    barrier,
                    kitt_id,
                    mood,
                    chunk_idx,
                    chunk_text,
                    true
                  )
                end

                pushed = Talks.broadcast_ws_pcm(kitt_id, chunk_idx, st.sample_rate, tail_slice)
                st.pushed_any or pushed
              else
                st.pushed_any
              end

            raw_pcm = st.pcm_rev |> Enum.reverse() |> IO.iodata_to_binary()
            even_total = byte_size(raw_pcm) - rem(byte_size(raw_pcm), 2)

            if even_total <= 0 do
              {:error, "Empty PCM stream from TTS server"}
            else
              aligned_pcm = binary_part(raw_pcm, 0, even_total)
              wav_bin = pcm_to_wav_binary(aligned_pcm, st.sample_rate)
              {:ok, wav_bin, pushed_final}
            end

          st.mode == :wav_fallback ->
            wav_bin = st.wav_rev |> Enum.reverse() |> IO.iodata_to_binary()

            pushed_any =
              push_wav_as_pcm_slices(wav_bin, kitt_id, mood, chunk_text, chunk_idx, barrier)

            {:ok, wav_bin, pushed_any}

          is_binary(resp.body) and byte_size(resp.body) > 0 ->
            if String.starts_with?(resp.body, "RIFF") do
              pushed_any =
                push_wav_as_pcm_slices(resp.body, kitt_id, mood, chunk_text, chunk_idx, barrier)

              {:ok, resp.body, pushed_any}
            else
              sr = parse_sample_rate_header(Req.Response.get_header(resp, "x-audio-sample-rate"))
              even_total = byte_size(resp.body) - rem(byte_size(resp.body), 2)
              aligned_pcm = binary_part(resp.body, 0, even_total)
              wav_bin = pcm_to_wav_binary(aligned_pcm, sr)

              pushed_any =
                push_wav_as_pcm_slices(wav_bin, kitt_id, mood, chunk_text, chunk_idx, barrier)

              {:ok, wav_bin, pushed_any}
            end

          true ->
            {:error, "Empty response from TTS server"}
        end

      {:ok, %{status: 404} = resp} ->
        st = Map.get(resp.private, :pcm_stream, init_state)

        err_body =
          if st.err_rev != [] do
            st.err_rev |> Enum.reverse() |> IO.iodata_to_binary()
          else
            resp.body
          end

        {:error_404, err_body}

      {:ok, %{status: status} = resp} ->
        st = Map.get(resp.private, :pcm_stream, init_state)

        err_body =
          if st.err_rev != [] do
            st.err_rev |> Enum.reverse() |> IO.iodata_to_binary()
          else
            resp.body
          end

        {:error, "API returned HTTP #{status}: #{inspect(err_body)}"}

      {:error, reason} ->
        {:error, "Request failed: #{inspect(reason)}"}
    end
  end

  defp emit_pcm_subchunks(
         <<slice::binary-size(@pcm_subchunk_bytes), rest::binary>>,
         sub_idx,
         pushed_any,
         kitt_id,
         mood,
         chunk_text,
         chunk_idx,
         sample_rate,
         barrier
       ) do
    if sub_idx == 0 do
      TurnBarrier.on_subchunk_zero(barrier, kitt_id, mood, chunk_idx, chunk_text, true)
    end

    pushed = Talks.broadcast_ws_pcm(kitt_id, chunk_idx, sample_rate, slice)

    emit_pcm_subchunks(
      rest,
      sub_idx + 1,
      pushed_any or pushed,
      kitt_id,
      mood,
      chunk_text,
      chunk_idx,
      sample_rate,
      barrier
    )
  end

  defp emit_pcm_subchunks(
         rem_carry,
         sub_idx,
         pushed_any,
         _kitt_id,
         _mood,
         _chunk_text,
         _chunk_idx,
         _sample_rate,
         _barrier
       ) do
    {sub_idx, pushed_any, rem_carry}
  end

  defp push_wav_as_pcm_slices(wav_binary, kitt_id, mood, chunk_text, chunk_idx, barrier) do
    case parse_wav_chunks(wav_binary) do
      {:ok,
       <<1::unsigned-little-16, _ch::unsigned-little-16, sample_rate::unsigned-little-32,
         _::binary>>, pcm_data}
      when sample_rate > 0 and byte_size(pcm_data) >= 2 ->
        {sub_idx, pushed_any, rem_carry} =
          emit_pcm_subchunks(
            pcm_data,
            0,
            false,
            kitt_id,
            mood,
            chunk_text,
            chunk_idx,
            sample_rate,
            barrier
          )

        even_rem = byte_size(rem_carry) - rem(byte_size(rem_carry), 2)

        if even_rem > 0 do
          if sub_idx == 0 do
            TurnBarrier.on_subchunk_zero(barrier, kitt_id, mood, chunk_idx, chunk_text, true)
          end

          pushed =
            Talks.broadcast_ws_pcm(
              kitt_id,
              chunk_idx,
              sample_rate,
              binary_part(rem_carry, 0, even_rem)
            )

          pushed_any or pushed
        else
          pushed_any
        end

      _ ->
        false
    end
  end

  defp parse_sample_rate_header([val | _]) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {sr, ""} when sr >= 8_000 and sr <= 96_000 -> sr
      _ -> @default_pcm_sample_rate
    end
  end

  defp parse_sample_rate_header(_), do: @default_pcm_sample_rate

  @doc """
  Wraps 16-bit mono `s16le` PCM bytes in a canonical RIFF WAVE header.
  """
  def pcm_to_wav_binary(pcm_binary, sample_rate \\ @default_pcm_sample_rate)
      when is_binary(pcm_binary) and is_integer(sample_rate) and sample_rate > 0 do
    byte_rate = sample_rate * 2

    fmt_body =
      <<1::unsigned-little-16, 1::unsigned-little-16, sample_rate::unsigned-little-32,
        byte_rate::unsigned-little-32, 2::unsigned-little-16, 16::unsigned-little-16>>

    build_wav_binary(fmt_body, pcm_binary)
  end

  defp maybe_push_chunk_ws(wav_binary, %Kitt{} = kitt, mood, chunk_text, chunk_idx, is_last) do
    if Talks.ws_v1_connected?(kitt.id) do
      case save_temp_chunk_audio(wav_binary, kitt) do
        {:ok, chunk_rel_path} ->
          pushed =
            Talks.broadcast_ws(
              kitt.id,
              %{
                type: "talk_chunk",
                mood: mood,
                message: chunk_text,
                audio_path: chunk_rel_path,
                chunk_index: chunk_idx,
                is_last: is_last
              },
              only_version: 1
            )

          if pushed do
            KittAgent.SystemActions.set_thinking(kitt.id, false)

            Logger.info(
              "TTS WS Stream (v1): Pushed chunk [#{chunk_idx + 1}] (#{chunk_rel_path}, is_last=#{is_last})"
            )
          end

          pushed

        {:error, reason} ->
          Logger.warning("TTS WS Stream: Failed to save temp chunk audio: #{inspect(reason)}")
          false
      end
    else
      false
    end
  end

  defp save_temp_chunk_audio(wav_binary, %Kitt{} = kitt) when is_binary(wav_binary) do
    try do
      {:ok, canonical_wav} = concat_wav_binaries([wav_binary])
      filename = "chunk_#{Ecto.UUID.generate()}.wav"
      local_rel_path = Kitts.path(kitt, filename)
      local_abs_path = Kitts.resource(kitt, filename)

      File.mkdir_p!(Path.dirname(local_abs_path))
      File.write!(local_abs_path, canonical_wav)

      Task.start(fn ->
        Process.sleep(120_000)
        File.rm(local_abs_path)
      end)

      {:ok, local_rel_path}
    rescue
      e -> {:error, e}
    end
  end

  defp save_audio(wav_binary, %Kitt{} = kitt) do
    filename = "#{Ecto.UUID.generate()}.wav"
    local_rel_path = Kitts.path(kitt, filename)
    local_abs_path = Kitts.resource(kitt, filename)

    File.mkdir_p!(Path.dirname(local_abs_path))

    case File.write(local_abs_path, wav_binary) do
      :ok -> {:ok, local_rel_path}
      {:error, reason} -> {:error, "Failed to write audio file: #{inspect(reason)}"}
    end
  end

  defp normalize_mood_key(mood) do
    (mood || "default")
    |> to_string()
    |> String.trim()
    |> String.downcase()
  end

  defp ensure_prefetch_table do
    case :ets.whereis(@prefetch_table) do
      :undefined ->
        try do
          :ets.new(@prefetch_table, [:named_table, :public, :set])
        rescue
          ArgumentError -> @prefetch_table
        end

      _tid ->
        prune_stale_prefetch_entries(@prefetch_table)
        @prefetch_table
    end
  end

  defp prune_stale_prefetch_entries(table) do
    cutoff = System.monotonic_time(:millisecond) - 60_000

    try do
      :ets.foldl(
        fn
          {key, _status, ts}, acc when ts < cutoff ->
            :ets.delete(table, key)
            acc

          _, acc ->
            acc
        end,
        :ok,
        table
      )
    rescue
      _ -> :ok
    end
  end

  defp wait_for_prev_key(_table, nil, _deadline), do: :ok

  defp wait_for_prev_key(table, prev_key, deadline) do
    case :ets.lookup(table, prev_key) do
      [{^prev_key, :in_progress, _ts}] ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(20)
          wait_for_prev_key(table, prev_key, deadline)
        else
          :ok
        end

      _ ->
        :ok
    end
  end

  defp await_prefetch_entry(table, key, deadline) do
    case :ets.lookup(table, key) do
      [{^key, {:done, {:ok, wav_binary, pushed?, via_v2?}}, _ts}] ->
        {:ok, wav_binary, pushed?, via_v2?}

      [{^key, {:done, {:ok, wav_binary, pushed?}}, _ts}] ->
        {:ok, wav_binary, pushed?, false}

      [{^key, {:done, {:ok, wav_binary}}, _ts}] ->
        {:ok, wav_binary, false, false}

      [{^key, :in_progress, ts}] ->
        now = System.monotonic_time(:millisecond)

        if now < deadline and now - ts < 60_000 do
          Process.sleep(20)
          await_prefetch_entry(table, key, deadline)
        else
          :ets.delete(table, key)
          :miss
        end

      _ ->
        :miss
    end
  end

  defp parse_wav_chunks(<<"RIFF", _riff_size::unsigned-little-32, "WAVE", rest::binary>>) do
    do_parse_wav_chunks(rest, nil, [])
  end

  defp parse_wav_chunks(_), do: {:error, "Invalid RIFF WAVE header"}

  defp do_parse_wav_chunks(<<>>, fmt_body, data_acc)
       when is_binary(fmt_body) and data_acc != [] do
    {:ok, fmt_body, IO.iodata_to_binary(Enum.reverse(data_acc))}
  end

  defp do_parse_wav_chunks(
         <<chunk_id::binary-size(4), chunk_size::unsigned-little-32, rest::binary>>,
         fmt_body,
         data_acc
       )
       when byte_size(rest) >= chunk_size do
    <<chunk_body::binary-size(^chunk_size), after_chunk::binary>> = rest
    pad = rem(chunk_size, 2)

    remaining =
      if pad == 1 and byte_size(after_chunk) >= 1 do
        <<_pad_byte::8, tail::binary>> = after_chunk
        tail
      else
        after_chunk
      end

    case chunk_id do
      "fmt " ->
        do_parse_wav_chunks(remaining, fmt_body || chunk_body, data_acc)

      "data" ->
        do_parse_wav_chunks(remaining, fmt_body, [chunk_body | data_acc])

      _other ->
        do_parse_wav_chunks(remaining, fmt_body, data_acc)
    end
  end

  defp do_parse_wav_chunks(_rest, fmt_body, data_acc)
       when is_binary(fmt_body) and data_acc != [] do
    {:ok, fmt_body, IO.iodata_to_binary(Enum.reverse(data_acc))}
  end

  defp do_parse_wav_chunks(_, _, _), do: {:error, "Incomplete WAV chunks"}

  defp build_silence_bytes(
         <<_audio_format::unsigned-little-16, _num_channels::unsigned-little-16,
           _sample_rate::unsigned-little-32, byte_rate::unsigned-little-32,
           block_align::unsigned-little-16, _rest::binary>>,
         seconds
       )
       when byte_rate > 0 and block_align > 0 and seconds > 0 do
    frames = trunc(byte_rate * seconds / block_align)
    :binary.copy(<<0>>, frames * block_align)
  end

  defp build_silence_bytes(_fmt_body, _seconds), do: <<>>

  defp build_wav_binary(fmt_body, data_body) do
    fmt_chunk = <<"fmt ", byte_size(fmt_body)::unsigned-little-32, fmt_body::binary>>
    data_chunk = <<"data", byte_size(data_body)::unsigned-little-32, data_body::binary>>
    riff_size = 4 + byte_size(fmt_chunk) + byte_size(data_chunk)
    <<"RIFF", riff_size::unsigned-little-32, "WAVE", fmt_chunk::binary, data_chunk::binary>>
  end
end
