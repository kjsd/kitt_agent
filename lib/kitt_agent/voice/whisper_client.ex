defmodule KittAgent.Voice.WhisperClient do
  @moduledoc """
  Zero-disk, 3-layer noise-immune Whisper STT client for `faster-whisper-server` / OpenAI Whisper:
  1. Pure-Elixir `< 0.2ms` in-memory RIFF WAV `max_db` + `active_rms_db` near-field gate.
  2. GPU `vad_filter=true` + deterministic `temperature=0.0` + `verbose_json` request parameters.
  3. Segment-level acoustic confidence (`avg_logprob`, `no_speech_prob`, `compression_ratio`) and
     30-second Mel-pad jump detection — preserving short robot commands (`"右！"`, `"止まれ"`, `"うん！"`)
     while eliminating room/mechanical noise hallucinations.
  """
  import Bitwise
  require Logger
  alias KittAgent.{ContextCache, StageLogger}
  alias KittAgent.Voice.AcousticFeatures

  @default_url "http://nina.local:8000/v1/audio/transcriptions"
  @default_model "deepdml/faster-whisper-large-v3-turbo-ct2"
  @default_lang "ja"
  @min_compressed_bytes 512

  # 100% non-conversational video outro / closed-caption credit signatures
  @hard_hallucinations [
    "ご視聴ありがとうございました",
    "ご視聴いただきありがとうございました",
    "ご覧いただきありがとうございました",
    "ご清聴ありがとうございました",
    "最後までご視聴",
    "チャンネル登録よろしく",
    "チャンネル登録と高評価",
    "チャンネル登録お願い",
    "高評価とチャンネル登録",
    "次の動画でお会いしましょう",
    "次回の動画でお会いしましょう",
    "また来週のビデオをお楽しみに",
    "サブタイトル & コメント",
    "Thank you for watching",
    "Thanks for watching",
    "Subtitles by",
    "Translated by",
    "Transcribed by",
    "Amara.org"
  ]

  # Standalone polite phrases frequently hallucinated by faster-whisper on room/desk noises,
  # yet preserved whenever genuinely spoken with real vocal-cord phonation & Whisper confidence.
  @suspect_standalone_phrases MapSet.new([
                                "ありがとうございました",
                                "どうもありがとうございました",
                                "誠にありがとうございました",
                                "大変ありがとうございました",
                                "ありがとうございます",
                                "おやすみなさい",
                                "ごちそうさまでした",
                                "お疲れ様でした",
                                "おつかれさまでした",
                                "失礼いたします",
                                "失礼しました",
                                "よろしくお願いします",
                                "よろしくお願いいたします",
                                "ではまた",
                                "それではまた"
                              ])

  @bracketed_caption_only_regex ~r/\A(?:\s*(?:【[^】]*】|\[[^\]]*\]|（[^）]*）|\([^\)]*\))\s*)+\z/u

  # Single-syllable breath/lip noises (while keeping real short words like "うん", "はい", "右", "何")
  @isolated_breath_noise_regex ~r/^(?:ん+|あ+っ?|え+っ?|う+っ?|お+っ?|っ+|ふ+ぅ?|は+ぁ?|へ+ぇ?|ほ+ぉ?)$/u

  def whisper_url do
    KittAgent.Configs.get_config("stt_url") ||
      Application.get_env(:kitt_agent, :whisper_url) ||
      @default_url
  end

  def api_key do
    KittAgent.Configs.get_config("stt_key") ||
      KittAgent.Configs.get_config("api_key") ||
      Application.get_env(:kitt_agent, :openai_key) ||
      System.get_env("OPENAI_API_KEY")
  end

  def model do
    KittAgent.Configs.get_config("stt_model") || @default_model
  end

  def language do
    KittAgent.Configs.get_config("stt_lang") || @default_lang
  end

  @doc """
  Transcribes an audio source completely in memory without `/tmp` file I/O. Accepts:
  - `%Plug.Upload{path: path, filename: filename}`
  - file path string (when an existing file on disk)
  - raw audio binary (RIFF WAV, WebM, Ogg, etc.)
  """
  def transcribe(audio_source, opts \\ [])

  def transcribe(%{path: path, filename: filename}, opts) when is_binary(path) do
    case File.read(path) do
      {:ok, binary} -> do_transcribe_binary(binary, filename || "speech.wav", opts)
      {:error, reason} -> {:error, "Failed to read uploaded audio: #{inspect(reason)}"}
    end
  end

  def transcribe(path, opts) when is_binary(path) and byte_size(path) < 1024 do
    if File.regular?(path) do
      case File.read(path) do
        {:ok, binary} -> do_transcribe_binary(binary, Path.basename(path), opts)
        {:error, reason} -> {:error, "Failed to read audio file: #{inspect(reason)}"}
      end
    else
      do_transcribe_binary(path, nil, opts)
    end
  end

  def transcribe(audio_binary, opts) when is_binary(audio_binary) do
    do_transcribe_binary(audio_binary, nil, opts)
  end

  defp do_transcribe_binary(audio_binary, explicit_filename, opts) do
    skip_gate? = Keyword.get(opts, :skip_level_gate, false)

    if not skip_gate? and not meaningful_audio_binary?(audio_binary) do
      StageLogger.stt_ignored("(low_audio_level)")
      {:ok, ""}
    else
      target_url = Keyword.get(opts, :url, whisper_url())
      target_key = Keyword.get(opts, :key, api_key())
      target_model = Keyword.get(opts, :model, model())
      target_lang = Keyword.get(opts, :lang, language())
      req_opts = Keyword.get(opts, :req_options, [])

      {detected_name, detected_mime} = detect_audio_container(audio_binary)
      filename = explicit_filename || detected_name
      mime_type = mime_from_filename(filename, detected_mime)

      multipart =
        Multipart.new()
        |> Multipart.add_part(
          Multipart.Part.file_content_field(
            filename,
            audio_binary,
            "file",
            [],
            filename: filename,
            content_type: mime_type
          )
        )
        |> Multipart.add_part(Multipart.Part.text_field(target_model, "model"))
        |> Multipart.add_part(Multipart.Part.text_field(target_lang, "language"))
        |> Multipart.add_part(Multipart.Part.text_field("verbose_json", "response_format"))
        |> Multipart.add_part(Multipart.Part.text_field("0.0", "temperature"))
        |> Multipart.add_part(Multipart.Part.text_field("true", "vad_filter"))

      content_type = Multipart.content_type(multipart, "multipart/form-data")
      body = Multipart.body_binary(multipart)

      headers =
        [{"Content-Type", content_type}] ++
          if is_binary(target_key) and target_key != "" do
            [{"Authorization", "Bearer #{target_key}"}]
          else
            []
          end

      base_req_opts =
        [
          body: body,
          headers: headers,
          receive_timeout: 60_000
        ] ++ connect_opts_unless_plug(target_url, req_opts)

      StageLogger.stt_started()
      acoustics = AcousticFeatures.analyze_binary(audio_binary)

      Logger.debug(
        "🎤 STT Request to #{target_url} (model: #{target_model}, bytes: #{byte_size(audio_binary)})"
      )

      case Req.post(target_url, Keyword.merge(base_req_opts, req_opts)) do
        {:ok, %{status: 200, body: resp_body}} when is_map(resp_body) ->
          raw_text = resp_body["text"] || ""
          confident_text = extract_confident_text(resp_body, acoustics)
          clean_text = filter_hallucination(confident_text, acoustics)

          Logger.debug("🎤 STT Result: \"#{raw_text}\" -> Confident/Filtered: \"#{clean_text}\"")

          if clean_text == "" do
            StageLogger.stt_ignored(raw_text)
          end

          {:ok, clean_text}

        {:ok, %{status: status, body: resp_body}} ->
          Logger.error("❌ STT API Error (#{status}): #{inspect(resp_body)}")
          {:error, "STT API returned status #{status}: #{inspect(resp_body)}"}

        {:error, reason} ->
          Logger.error("❌ STT Network Error: #{inspect(reason)}")
          {:error, reason}
      end
    end
  end

  defp connect_opts_unless_plug(url, req_opts) do
    if Keyword.has_key?(req_opts, :plug) or Keyword.has_key?(req_opts, :connect_options) do
      []
    else
      case ContextCache.lan_connect_options(url) do
        [] -> []
        conn_opts -> [connect_options: conn_opts]
      end
    end
  end

  @doc """
  Detects container filename and MIME type from magic bytes.
  """
  def detect_audio_container(<<"RIFF", _::little-32, "WAVE", _::binary>>),
    do: {"speech.wav", "audio/wav"}

  def detect_audio_container(<<"OggS", _::binary>>),
    do: {"speech.ogg", "audio/ogg"}

  def detect_audio_container(<<0x1A, 0x45, 0xDF, 0xA3, _::binary>>),
    do: {"speech.webm", "audio/webm"}

  def detect_audio_container(_),
    do: {"speech.wav", "application/octet-stream"}

  defp mime_from_filename(filename, fallback) when is_binary(filename) do
    case Path.extname(filename) |> String.downcase() do
      ".wav" -> "audio/wav"
      ".mp3" -> "audio/mpeg"
      ".m4a" -> "audio/m4a"
      ".webm" -> "audio/webm"
      ".ogg" -> "audio/ogg"
      _ -> fallback
    end
  end

  @doc """
  Fast `< 0.2ms` in-memory near-field acoustic gate.
  Evaluates peak + active-sample RMS (`abs(s) >= 250`) on RIFF WAVE inputs so pre-roll/tail
  silence padding never dilutes short commands while faint background noise is rejected.
  """
  def meaningful_audio_binary?(<<"RIFF", _::little-32, "WAVE", _::binary>> = wav_bin) do
    case analyze_wav_levels_db(wav_bin) do
      {:ok, %{max_db: max_db, active_rms_db: active_rms_db}} ->
        max_db > -34.0 and active_rms_db > -41.0

      :error ->
        byte_size(wav_bin) > 44
    end
  end

  def meaningful_audio_binary?(bin) when is_binary(bin) do
    byte_size(bin) >= @min_compressed_bytes
  end

  @doc """
  Parses 16-bit PCM (format 1) or 32-bit IEEE float (format 3) RIFF WAVE binaries in memory
  and returns `{:ok, %{max_db: float(), rms_db: float(), active_rms_db: float()}}` or `:error`.
  """
  def analyze_wav_levels_db(<<"RIFF", _riff_size::little-unsigned-32, "WAVE", rest::binary>>) do
    case parse_wav_chunks(rest, nil) do
      {:ok, {audio_format, bits_per_sample}, pcm_data} ->
        compute_levels_db(audio_format, bits_per_sample, pcm_data)

      :error ->
        :error
    end
  end

  def analyze_wav_levels_db(_), do: :error

  defp parse_wav_chunks(<<"fmt ", chunk_size::little-unsigned-32, rest::binary>>, _fmt)
       when chunk_size >= 16 and byte_size(rest) >= chunk_size do
    <<fmt_body::binary-size(^chunk_size), tail::binary>> = rest

    <<audio_format::little-unsigned-16, _channels::little-unsigned-16,
      _sample_rate::little-unsigned-32, _byte_rate::little-unsigned-32,
      _block_align::little-unsigned-16, bits_per_sample::little-unsigned-16, _::binary>> =
      fmt_body

    padded_tail = skip_riff_pad(tail, chunk_size)
    parse_wav_chunks(padded_tail, {audio_format, bits_per_sample})
  end

  defp parse_wav_chunks(<<"data", chunk_size::little-unsigned-32, rest::binary>>, fmt)
       when not is_nil(fmt) do
    actual_bytes = min(chunk_size, byte_size(rest))
    <<pcm_data::binary-size(^actual_bytes), _::binary>> = rest
    {:ok, fmt, pcm_data}
  end

  defp parse_wav_chunks(
         <<_id::binary-size(4), chunk_size::little-unsigned-32, rest::binary>>,
         fmt
       ) do
    skip_bytes = chunk_size + (chunk_size &&& 1)

    if byte_size(rest) >= skip_bytes do
      <<_skipped::binary-size(^skip_bytes), tail::binary>> = rest
      parse_wav_chunks(tail, fmt)
    else
      :error
    end
  end

  defp parse_wav_chunks(_, _), do: :error

  defp skip_riff_pad(bin, chunk_size) do
    if (chunk_size &&& 1) == 1 and byte_size(bin) >= 1 do
      <<_pad::8, rest::binary>> = bin
      rest
    else
      bin
    end
  end

  defp compute_levels_db(1, 16, pcm_data) when byte_size(pcm_data) >= 2 do
    total_samples = div(byte_size(pcm_data), 2)
    stride = max(1, div(total_samples, 16_000))
    step_bytes = (stride - 1) * 2

    {peak, sum_sq, count, active_sum_sq, active_count} =
      scan_pcm16(pcm_data, step_bytes, 0, 0.0, 0, 0.0, 0)

    if count == 0 or peak == 0 do
      {:ok, %{max_db: -91.0, rms_db: -91.0, active_rms_db: -91.0}}
    else
      max_db = 20.0 * :math.log10(peak / 32768.0)
      rms = :math.sqrt(sum_sq / count)
      rms_db = if rms > 0.0, do: 20.0 * :math.log10(rms / 32768.0), else: -91.0

      active_rms_db =
        if active_count > 0 do
          active_rms = :math.sqrt(active_sum_sq / active_count)
          20.0 * :math.log10(active_rms / 32768.0)
        else
          rms_db
        end

      {:ok, %{max_db: max_db, rms_db: rms_db, active_rms_db: active_rms_db}}
    end
  end

  defp compute_levels_db(3, 32, pcm_data) when byte_size(pcm_data) >= 4 do
    total_samples = div(byte_size(pcm_data), 4)
    stride = max(1, div(total_samples, 16_000))
    step_bytes = (stride - 1) * 4

    {peak, sum_sq, count, active_sum_sq, active_count} =
      scan_float32(pcm_data, step_bytes, 0.0, 0.0, 0, 0.0, 0)

    if count == 0 or peak <= 1.0e-9 do
      {:ok, %{max_db: -91.0, rms_db: -91.0, active_rms_db: -91.0}}
    else
      max_db = 20.0 * :math.log10(peak)
      rms = :math.sqrt(sum_sq / count)
      rms_db = if rms > 1.0e-9, do: 20.0 * :math.log10(rms), else: -91.0

      active_rms_db =
        if active_count > 0 do
          active_rms = :math.sqrt(active_sum_sq / active_count)
          20.0 * :math.log10(active_rms)
        else
          rms_db
        end

      {:ok, %{max_db: max_db, rms_db: rms_db, active_rms_db: active_rms_db}}
    end
  end

  defp compute_levels_db(_, _, _), do: :error

  defp scan_pcm16(
         <<sample::little-signed-16, rest::binary>>,
         step_bytes,
         peak,
         sum_sq,
         count,
         act_sq,
         act_cnt
       ) do
    abs_s = abs(sample)
    new_peak = if abs_s > peak, do: abs_s, else: peak
    f = sample * 1.0
    sq = f * f
    new_sum = sum_sq + sq

    {next_act_sq, next_act_cnt} =
      if abs_s >= 250, do: {act_sq + sq, act_cnt + 1}, else: {act_sq, act_cnt}

    if step_bytes > 0 and byte_size(rest) >= step_bytes do
      <<_skip::binary-size(^step_bytes), next::binary>> = rest
      scan_pcm16(next, step_bytes, new_peak, new_sum, count + 1, next_act_sq, next_act_cnt)
    else
      scan_pcm16(rest, step_bytes, new_peak, new_sum, count + 1, next_act_sq, next_act_cnt)
    end
  end

  defp scan_pcm16(_, _step_bytes, peak, sum_sq, count, act_sq, act_cnt),
    do: {peak, sum_sq, count, act_sq, act_cnt}

  defp scan_float32(
         <<sample::little-float-32, rest::binary>>,
         step_bytes,
         peak,
         sum_sq,
         count,
         act_sq,
         act_cnt
       ) do
    abs_s = abs(sample)
    new_peak = if abs_s > peak, do: abs_s, else: peak
    sq = sample * sample
    new_sum = sum_sq + sq

    {next_act_sq, next_act_cnt} =
      if abs_s >= 0.0075, do: {act_sq + sq, act_cnt + 1}, else: {act_sq, act_cnt}

    if step_bytes > 0 and byte_size(rest) >= step_bytes do
      <<_skip::binary-size(^step_bytes), next::binary>> = rest
      scan_float32(next, step_bytes, new_peak, new_sum, count + 1, next_act_sq, next_act_cnt)
    else
      scan_float32(rest, step_bytes, new_peak, new_sum, count + 1, next_act_sq, next_act_cnt)
    end
  end

  defp scan_float32(_, _step_bytes, peak, sum_sq, count, act_sq, act_cnt),
    do: {peak, sum_sq, count, act_sq, act_cnt}

  @doc """
  Filters `verbose_json` Whisper segments using acoustic confidence metrics
  (`no_speech_prob`, `avg_logprob`, `compression_ratio`, and 30-second Mel-pad jump detection),
  tightening thresholds for standalone high-risk hallucination phrases (e.g. `"ありがとうございました"`).
  Falls back gracefully to `body["text"]` when segment metadata is absent.
  """
  def extract_confident_text(body, acoustics \\ nil)

  def extract_confident_text(%{"segments" => segments} = body, _acoustics) when is_list(segments) do
    if segments == [] do
      ""
    else
      audio_duration = body["duration"]
      whole_suspect? = suspect_hallucination_phrase?(to_string(body["text"] || ""))

      segments
      |> Enum.filter(&confident_segment?(&1, audio_duration, whole_suspect?))
      |> Enum.map(fn seg -> String.trim(to_string(seg["text"] || "")) end)
      |> Enum.reject(&(&1 == ""))
      |> Enum.join(" ")
    end
  end

  def extract_confident_text(%{"text" => text}, _acoustics) when is_binary(text), do: text
  def extract_confident_text(_, _acoustics), do: ""

  defp confident_segment?(seg, audio_duration, whole_suspect?) when is_map(seg) do
    text = String.trim(to_string(seg["text"] || ""))
    core = strip_non_speech_marks(text)
    char_len = String.length(core)
    suspect? = whole_suspect? or suspect_hallucination_phrase?(text)

    no_speech_prob = to_float(seg["no_speech_prob"], 0.0)
    avg_logprob = to_float(seg["avg_logprob"], -0.2)
    compression_ratio = to_float(seg["compression_ratio"], 1.0)
    seg_end = to_float(seg["end"], 0.0)

    mel_pad_hallucination? =
      is_number(audio_duration) and audio_duration > 0.0 and audio_duration < 10.0 and
        seg_end > audio_duration + 3.0 and seg_end >= 25.0

    min_logprob =
      cond do
        suspect? -> -0.52
        char_len <= 4 -> -0.60
        true -> -0.90
      end

    max_no_speech =
      cond do
        suspect? -> 0.25
        char_len <= 4 -> 0.35
        true -> 0.60
      end

    valid? =
      char_len > 0 and
        not mel_pad_hallucination? and
        no_speech_prob < max_no_speech and
        compression_ratio < 2.4 and
        avg_logprob > min_logprob

    unless valid? do
      Logger.debug(
        "🚫 STT Segment rejected: \"#{text}\" (avg_logprob=#{Float.round(avg_logprob, 2)}, no_speech=#{Float.round(no_speech_prob, 2)}, suspect=#{suspect?}, end=#{Float.round(seg_end, 1)}s)"
      )
    end

    valid?
  end

  defp confident_segment?(_, _, _), do: false

  defp to_float(v, _default) when is_float(v), do: v
  defp to_float(v, _default) when is_integer(v), do: v * 1.0
  defp to_float(_, default), do: default

  @doc """
  Filters unambiguous subtitle/outro signatures, closed-caption tags, isolated single-syllable
  breath noises, AND acoustically unvoiced phantom hallucinations while preserving short commands
  (`"右！"`, `"止まれ"`, `"うん！"`) and genuine spoken polite phrases (`"ありがとうございました"`, `"おやすみなさい"`).
  """
  def filter_hallucination(text, acoustics \\ nil)
  def filter_hallucination(nil, _acoustics), do: ""

  def filter_hallucination(text, acoustics) when is_binary(text) do
    trimmed = String.trim(text)

    if trimmed == "" do
      ""
    else
      core = strip_non_speech_marks(trimmed)

      is_hard_hallucination =
        Enum.any?(@hard_hallucinations, fn h -> String.contains?(trimmed, h) end) or
          Regex.match?(@bracketed_caption_only_regex, trimmed)

      is_garbage = core == "" or Regex.match?(@isolated_breath_noise_regex, core)
      is_unvoiced_phantom = not acoustically_plausible_speech?(trimmed, core, acoustics)

      cond do
        is_hard_hallucination or is_garbage ->
          Logger.debug("🚫 STT Hallucination/Garbage filtered: [#{trimmed}]")
          ""

        is_unvoiced_phantom ->
          Logger.info(
            "🚫 STT Acoustic Guard rejected unvoiced noise hallucination: [#{trimmed}] " <>
              "(voiced_ms=#{inspect(acoustics && acoustics[:voiced_duration_ms])}, " <>
              "pitch=#{inspect(acoustics && acoustics[:pitch_hz_mean])})"
          )

          ""

        true ->
          trimmed
      end
    end
  end

  def suspect_hallucination_phrase?(text) when is_binary(text) do
    clauses =
      text
      |> String.replace(~r/(?:【[^】]*】|\[[^\]]*\]|（[^）]*）|\([^\)]*\))/u, " ")
      |> String.split(~r/[\s、，,。．？！!\?…・]+/u, trim: true)
      |> Enum.map(&strip_non_speech_marks/1)
      |> Enum.reject(&(&1 == ""))

    clauses != [] and
      Enum.all?(clauses, &MapSet.member?(@suspect_standalone_phrases, &1))
  end

  def suspect_hallucination_phrase?(_), do: false

  defp acoustically_plausible_speech?(trimmed, core, %{valid_pcm?: true} = acoustics) do
    char_len = String.length(core)
    voiced_ms = acoustics[:voiced_duration_ms] || 0
    total_ms = acoustics[:total_duration_ms] || 0
    pitch = acoustics[:pitch_hz_mean]

    cond do
      suspect_hallucination_phrase?(trimmed) ->
        min_voiced = if char_len >= 16, do: 500, else: 210
        voiced_ms >= min_voiced and not is_nil(pitch)

      char_len >= 5 and total_ms >= 400 and voiced_ms < 75 and is_nil(pitch) ->
        false

      true ->
        true
    end
  end

  defp acoustically_plausible_speech?(_trimmed, _core, _acoustics), do: true

  defp strip_non_speech_marks(text) when is_binary(text) do
    String.replace(text, ~r/[\p{P}\p{S}\s、。．？！…ー〜～・♪♫]/u, "")
  end

  @doc """
  Verifies connection to the STT API endpoint.
  """
  def check_connection(url, key) do
    if is_nil(url) or url == "" do
      {:error, "STT URL is required"}
    else
      headers =
        if key && key != "" do
          [{"Authorization", "Bearer #{key}"}]
        else
          []
        end

      base_url =
        if String.ends_with?(url, "/audio/transcriptions") do
          String.replace_trailing(url, "/audio/transcriptions", "/models")
        else
          url
        end

      case Req.get(
             base_url,
             headers: headers,
             connect_options: ContextCache.lan_connect_options(base_url),
             receive_timeout: 10_000
           ) do
        {:ok, %{status: status}} when status in 200..299 ->
          {:ok, "Connected successfully (Status: #{status})"}

        {:ok, %{status: 401}} ->
          {:error, "Authentication failed (401 Unauthorized). Check API Key."}

        {:ok, %{status: status}} ->
          {:ok, "Server responded with status #{status}"}

        {:error, reason} ->
          {:error, "Connection failed: #{inspect(reason)}"}
      end
    end
  end
end
