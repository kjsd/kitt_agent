defmodule KittAgentWeb.TalkerSocket do
  @moduledoc """
  WebSocket handler (`GET /kitts/:id/ws`, `?v=2`, and `?v=3`) for `kitt_talker` clients.

  - **Protocol v1 (default)**: Backward-compatible JSON `talk_chunk` / `talk_complete` push.
  - **Protocol v2 (`?v=2`)**:
    - Upstream: `audio_stream_start` / `audio_stream_commit` / `audio_stream_abort` text JSON +
      `<<0x01, seq::unsigned-big-32, pcm_s16le::binary>>` binary PCM frames (capped at 20s / 640KB).
    - Downstream: `stt` / `talk_meta` / `talk_complete` / `audio_interrupt` text JSON +
      `<<0x02, chunk_index::unsigned-big-32, sample_rate::unsigned-big-32, pcm_s16le::binary>>`.
  - **Protocol v3 (`?v=3`)**:
    - Thin full-duplex client streams `<<0x03, flags::8, max_prob_u8::8, max_rms_u16::big-16, pcm::binary>>`
      96ms PCM frames + `{"type": "audio_dtx_idle"}` without muting the mic during Kitt's speech.
    - Server (`StreamSegmenter` + `Speakers.self_echo_turn?/4` + `TurnCoalescer`) handles:
      - 960ms pre-roll & consonant-tolerant onset (zero clipped beginnings)
      - Per-`kitt_id` self-echo suppression (preserving all children's & teachers' voices)
      - 4-tier semantic turn-taking (`:immediate` 0ms emergency stop with `audio_interrupt`,
        `:complete` 600ms, `:incomplete` 2,000ms, `:filler` 3,000ms)
      - Server-driven `{"type": "vad_state", "listening": bool}` and
        `{"type": "turn_committed", "text": "..."}` (ACK beep trigger on client).
  """
  @behaviour WebSock

  alias KittAgent.{ContextCache, Speakers, Talks}
  alias KittAgent.Datasets.Content
  alias KittAgent.Talks.Queue
  alias KittAgent.Voice.{AcousticFeatures, StreamSegmenter, TurnCoalescer, TurnCoordinator, WhisperClient}

  require Logger

  # 20 seconds @ 16kHz 16-bit mono = 640,000 bytes
  @max_stream_pcm_bytes 640_000
  @default_hold_timeout_ms 8_000

  @impl true
  def init(%{kitt_id: kitt_id} = opts) do
    protocol_version = Map.get(opts, :protocol_version, 1)
    callers = Map.get(opts, :callers, [self() | Process.get(:"$callers", [])])
    {:ok, _} = Talks.register_ws(kitt_id, protocol_version)

    Logger.info(
      "TalkerSocket: Client connected for Kitt #{kitt_id} (v=#{protocol_version}, pid=#{inspect(self())})"
    )

    drain_pending_queue(kitt_id)

    segmenter_opts = Map.get(opts, :segmenter_opts, [])
    coalescer_opts = Map.get(opts, :coalescer_opts, [])

    state = %{
      kitt_id: kitt_id,
      protocol_version: protocol_version,
      vad_active: false,
      segmenter: StreamSegmenter.new(segmenter_opts),
      v3_seq: 0,
      stream_seq: nil,
      stream_sample_rate: 16_000,
      pcm_chunks_rev: [],
      pcm_bytes: 0,
      in_flight_stt: 0,
      held_utterances: [],
      held_audio_obs: nil,
      hold_timer_ref: nil,
      hold_timeout_ms: Map.get(opts, :hold_timeout_ms, @default_hold_timeout_ms),
      coalescer_opts: coalescer_opts,
      stt_opts: Map.get(opts, :stt_opts, []),
      voiceprint_opts: Map.get(opts, :voiceprint_opts, []),
      turn_opts: Map.get(opts, :turn_opts, []),
      callers: callers
    }

    welcome =
      Jason.encode!(%{
        type: "connected",
        kitt_id: kitt_id,
        protocol_version: protocol_version
      })

    {:push, {:text, welcome}, state}
  end

  @impl true
  def handle_in({"ping", _opts}, state) do
    {:push, {:text, ~s({"type":"pong"})}, state}
  end

  # --- Protocol v3: Thin Full-Duplex DTX Binary Frame (`0x03`) ---

  def handle_in({<<0x03, payload::binary>>, [opcode: :binary]}, state) do
    {next_seg, events} = StreamSegmenter.feed_payload(state.segmenter, payload)

    state =
      %{state | segmenter: next_seg}
      |> then(fn s ->
        if next_seg.speaking?, do: arm_active_speech_watchdog(s), else: s
      end)

    apply_segmenter_events(events, state)
  end

  # --- Protocol v2: Client-Segmented Binary PCM (`0x01`) ---

  def handle_in({<<0x01, seq::unsigned-big-32, pcm_chunk::binary>>, [opcode: :binary]}, state) do
    if is_nil(state.stream_seq) or seq == state.stream_seq do
      remaining_cap = max(0, @max_stream_pcm_bytes - state.pcm_bytes)
      even_cap = remaining_cap - rem(remaining_cap, 2)
      chunk_even_len = min(byte_size(pcm_chunk) - rem(byte_size(pcm_chunk), 2), even_cap)

      if chunk_even_len > 0 do
        slice = binary_part(pcm_chunk, 0, chunk_even_len)

        next_state = %{
          state
          | stream_seq: seq,
            pcm_chunks_rev: [slice | state.pcm_chunks_rev],
            pcm_bytes: state.pcm_bytes + chunk_even_len
        }

        {:ok, next_state}
      else
        {:ok, state}
      end
    else
      {:ok, state}
    end
  end

  def handle_in({_other_bin, [opcode: :binary]}, state) do
    {:ok, state}
  end

  # --- Text JSON Frames ---

  def handle_in({text, _opts}, state) when is_binary(text) do
    case Jason.decode(text) do
      {:ok, %{"type" => "ping"}} ->
        {:push, {:text, ~s({"type":"pong"})}, state}

      {:ok, %{"type" => "audio_dtx_idle"}} ->
        {next_seg, events} = StreamSegmenter.flush_on_dtx_idle(state.segmenter)
        apply_segmenter_events(events, %{state | segmenter: next_seg})

      {:ok, %{"type" => "playback_state", "playing" => playing}} when is_boolean(playing) ->
        Speakers.mark_kitt_playback_state(state.kitt_id, playing)
        {:ok, state}

      {:ok, %{"type" => "audio_stream_start"} = msg} ->
        state = cancel_hold_timer(state)
        ContextCache.prewarm_async(state.kitt_id)

        seq = parse_non_neg_int(msg["seq"], 0)
        sample_rate = parse_pos_int(msg["sample_rate"], 16_000)

        next_state = %{
          state
          | vad_active: true,
            stream_seq: seq,
            stream_sample_rate: sample_rate,
            pcm_chunks_rev: [],
            pcm_bytes: 0
        }

        next_state =
          if next_state.held_utterances != [] do
            arm_hold_timer(next_state)
          else
            next_state
          end

        {:ok, next_state}

      {:ok, %{"type" => "audio_stream_commit"} = msg} ->
        req_seq = msg["seq"]
        seq_matches? = is_nil(req_seq) or req_seq == state.stream_seq

        if seq_matches? and state.pcm_bytes > 0 do
          pcm_bin = state.pcm_chunks_rev |> Enum.reverse() |> IO.iodata_to_binary()
          wav_bin = build_pcm16_wav_binary(pcm_bin, state.stream_sample_rate)
          seq = state.stream_seq || 0
          spawn_stt_task(wav_bin, seq, %{speaker_overlap?: false}, state, :v2)

          next_state = %{
            state
            | vad_active: false,
              pcm_chunks_rev: [],
              pcm_bytes: 0,
              in_flight_stt: state.in_flight_stt + 1
          }

          {:ok, next_state}
        else
          {pushes, next_state} =
            %{state | vad_active: false, pcm_chunks_rev: [], pcm_bytes: 0}
            |> maybe_flush_or_hold()

          reply_with_pushes(pushes, next_state)
        end

      {:ok, %{"type" => "audio_stream_abort"}} ->
        {pushes, next_state} =
          %{state | vad_active: false, pcm_chunks_rev: [], pcm_bytes: 0}
          |> maybe_flush_or_hold()

        reply_with_pushes(pushes, next_state)

      {:ok, %{"type" => "barge_in"}} ->
        _ = TurnCoordinator.cancel_if_thinking(state.kitt_id)
        {:ok, state}

      _ ->
        {:ok, state}
    end
  end

  # --- Async Server Messages ---

  @impl true
  def handle_info({:audio_obs_result, _seq, audio_obs}, state) do
    merged_obs = Speakers.prefer_richer_audio_obs(state.held_audio_obs, audio_obs)
    {:ok, %{state | held_audio_obs: merged_obs}}
  end

  # Unified Protocol v3 STT segment completion (carries audio_obs + speaker_overlap? metadata)
  def handle_info({:stt_segment_result, seq, stt_res, audio_obs, seg_meta}, state) do
    handle_completed_stt(seq, stt_res, audio_obs, seg_meta, state)
  end

  # Protocol v2 legacy STT completion
  def handle_info({:stt_result, seq, stt_res}, state) do
    handle_completed_stt(seq, stt_res, state.held_audio_obs, %{speaker_overlap?: false}, state)
  end

  def handle_info(:flush_coalesced_turn, state) do
    cond do
      state.vad_active ->
        {:ok, arm_active_speech_watchdog(state)}

      state.in_flight_stt > 0 ->
        {:ok, schedule_coalesce_timer(state, 250)}

      state.held_utterances != [] ->
        {pushes, next_state} = flush_held_utterances_now(%{state | hold_timer_ref: nil}, false)
        reply_with_pushes(pushes, next_state)

      true ->
        {:ok, %{state | hold_timer_ref: nil, held_audio_obs: nil}}
    end
  end

  def handle_info(:active_speech_watchdog_expired, state) do
    Logger.warning(
      "⏰ TalkerSocket: Active speech watchdog expired for Kitt #{state.kitt_id}; resetting segmenter"
    )

    state = %{
      state
      | hold_timer_ref: nil,
        vad_active: false,
        segmenter: StreamSegmenter.reset(state.segmenter)
    }

    {pushes, next_state} = flush_held_utterances_now(state, false)
    reply_with_pushes(pushes, next_state)
  end

  def handle_info(:flush_held_timeout, state) do
    {pushes, next_state} =
      %{state | hold_timer_ref: nil, vad_active: false}
      |> flush_held_utterances_now(false)

    reply_with_pushes(pushes, next_state)
  end

  def handle_info({:ws_push, json_text}, state) when is_binary(json_text) do
    {:push, {:text, json_text}, state}
  end

  def handle_info({:ws_push_binary, bin_frame}, state) when is_binary(bin_frame) do
    {:push, {:binary, bin_frame}, state}
  end

  def handle_info(_msg, state) do
    {:ok, state}
  end

  @impl true
  def terminate(reason, %{kitt_id: kitt_id} = state) do
    _ = cancel_hold_timer(state)
    Speakers.mark_kitt_playback_state(kitt_id, false)

    Logger.info(
      "TalkerSocket: Client disconnected for Kitt #{kitt_id} (reason=#{inspect(reason)})"
    )

    :ok
  end

  def terminate(_reason, _state), do: :ok

  @doc """
  Wraps raw 16-bit mono `s16le` PCM bytes in a canonical 44-byte RIFF WAVE header in memory.
  """
  def build_pcm16_wav_binary(pcm_binary, sample_rate \\ 16_000)
      when is_binary(pcm_binary) and is_integer(sample_rate) and sample_rate > 0 do
    data_size = byte_size(pcm_binary)
    byte_rate = sample_rate * 2
    riff_size = 36 + data_size

    <<"RIFF", riff_size::little-unsigned-32, "WAVE", "fmt ", 16::little-unsigned-32,
      1::little-unsigned-16, 1::little-unsigned-16, sample_rate::little-unsigned-32,
      byte_rate::little-unsigned-32, 2::little-unsigned-16, 16::little-unsigned-16, "data",
      data_size::little-unsigned-32, pcm_binary::binary>>
  end

  # -- Protocol v3 Segmenter Event Application --

  defp apply_segmenter_events(events, state) do
    {pushes_rev, next_state} =
      Enum.reduce(events, {[], state}, fn event, {acc_pushes, acc_state} ->
        case event do
          :started ->
            ContextCache.prewarm_async(acc_state.kitt_id)

            updated =
              %{acc_state | vad_active: true}
              |> arm_active_speech_watchdog()

            push = {:text, Jason.encode!(%{type: "vad_state", listening: true})}
            {[push | acc_pushes], updated}

          {:segment, wav_bin, seg_meta} ->
            seq = acc_state.v3_seq + 1
            spawn_stt_task(wav_bin, seq, seg_meta, acc_state, :v3)

            updated = %{
              acc_state
              | v3_seq: seq,
                vad_active: acc_state.segmenter.speaking?,
                in_flight_stt: acc_state.in_flight_stt + 1
            }

            push = {:text, Jason.encode!(%{type: "vad_state", listening: false})}
            {[push | acc_pushes], updated}

          :aborted ->
            updated =
              %{acc_state | vad_active: false}
              |> maybe_rearm_after_ignored_segment()

            push = {:text, Jason.encode!(%{type: "vad_state", listening: false})}
            {[push | acc_pushes], updated}
        end
      end)

    reply_with_pushes(Enum.reverse(pushes_rev), next_state)
  end

  # -- Unified STT Completion & Semantic Coalescing --

  defp handle_completed_stt(seq, stt_res, audio_obs, seg_meta, state) do
    in_flight = max(0, state.in_flight_stt - 1)
    speaker_overlap? = Map.get(seg_meta || %{}, :speaker_overlap?, false) == true

    recognized =
      case stt_res do
        {:ok, text} when is_binary(text) -> String.trim(text)
        _ -> ""
      end

    state = %{state | in_flight_stt: in_flight}

    cond do
      recognized != "" and
          Speakers.self_echo_turn?(state.kitt_id, recognized, audio_obs,
            speaker_active: speaker_overlap?
          ) ->
        Logger.info("🔇 TalkerSocket: Suppressed Kitt #{state.kitt_id} self-echo: \"#{recognized}\"")
        next_state = maybe_rearm_after_ignored_segment(state)
        {:ok, next_state}

      recognized != "" ->
        merged_obs = Speakers.prefer_richer_audio_obs(state.held_audio_obs, audio_obs)
        held = state.held_utterances ++ [recognized]
        combined = Enum.join(held, " ")

        updated = %{state | held_utterances: held, held_audio_obs: merged_obs}

        if state.protocol_version >= 3 do
          handle_v3_coalescing(combined, updated)
        else
          {pushes, next_state} = maybe_flush_or_hold(updated)
          reply_with_pushes(pushes, next_state)
        end

      true ->
        next_state =
          if state.protocol_version >= 3 do
            maybe_rearm_after_ignored_segment(state)
          else
            {_pushes, s} = maybe_flush_or_hold(state)
            s
          end

        if in_flight == 0 and next_state.held_utterances == [] and not next_state.vad_active do
          clean_state = next_state |> cancel_hold_timer() |> Map.put(:held_audio_obs, nil)

          if state.protocol_version == 2 do
            msg = Jason.encode!(%{type: "stt_ignored", seq: seq})
            {:push, {:text, msg}, clean_state}
          else
            {:ok, clean_state}
          end
        else
          {:ok, next_state}
        end
    end
  end

  defp handle_v3_coalescing(combined, state) do
    kind = TurnCoalescer.classify(combined)
    hold_ms = TurnCoalescer.hold_duration_ms(combined, state.coalescer_opts)

    cond do
      # Emergency mBot2 stop/safety lane: fire immediately at 0ms + interrupt audio!
      kind == :immediate ->
        Logger.info("🛑 TalkerSocket: Immediate emergency command for Kitt #{state.kitt_id}: \"#{combined}\"")
        _ = TurnCoordinator.cancel_if_thinking(state.kitt_id)
        Talks.broadcast_ws(state.kitt_id, %{type: "audio_interrupt"})
        {pushes, next_state} = flush_held_utterances_now(state, true)
        reply_with_pushes(pushes, next_state)

      state.vad_active or state.in_flight_stt > 0 ->
        {:ok, arm_active_speech_watchdog(state)}

      hold_ms <= 0 ->
        {pushes, next_state} = flush_held_utterances_now(state, false)
        reply_with_pushes(pushes, next_state)

      true ->
        Logger.debug(
          "⏳ TalkerSocket: Coalescing hold (#{kind}, #{hold_ms}ms) for Kitt #{state.kitt_id}: \"#{combined}\""
        )

        {:ok, schedule_coalesce_timer(state, hold_ms)}
    end
  end

  defp maybe_rearm_after_ignored_segment(state) do
    cond do
      state.vad_active ->
        arm_active_speech_watchdog(state)

      state.held_utterances != [] and state.in_flight_stt == 0 ->
        combined = Enum.join(state.held_utterances, " ")
        hold_ms = TurnCoalescer.hold_duration_ms(combined, state.coalescer_opts)
        schedule_coalesce_timer(state, max(1, hold_ms))

      state.in_flight_stt == 0 ->
        cancel_hold_timer(state)

      true ->
        state
    end
  end

  defp maybe_flush_or_hold(%{held_utterances: []} = state) do
    {[], cancel_hold_timer(state)}
  end

  defp maybe_flush_or_hold(%{vad_active: vad_active, in_flight_stt: in_flight} = state)
       when vad_active or in_flight > 0 do
    {[], arm_hold_timer(state)}
  end

  defp maybe_flush_or_hold(state) do
    flush_held_utterances_now(state, false)
  end

  defp flush_held_utterances_now(%{held_utterances: []} = state, _immediate?) do
    {[], state |> cancel_hold_timer() |> Map.put(:held_audio_obs, nil)}
  end

  defp flush_held_utterances_now(%{held_utterances: phrases} = state, immediate?) do
    state = cancel_hold_timer(state)
    combined = Enum.join(phrases, " ")

    speaker_res =
      safe_identify_speaker(state.kitt_id, combined, state.held_audio_obs, state.callers)

    turn_opts =
      state.turn_opts
      |> Keyword.put_new(:callers, state.callers)
      |> Keyword.put(:speaker_identified?, true)
      |> maybe_put_speaker_opt(speaker_res)

    _ = TurnCoordinator.submit_utterance(state.kitt_id, combined, turn_opts)

    pushes =
      if state.protocol_version >= 3 do
        [
          {:text,
           Jason.encode!(%{
             type: "turn_committed",
             text: combined,
             immediate: immediate?
           })}
        ]
      else
        []
      end

    {pushes, %{state | held_utterances: [], held_audio_obs: nil}}
  end

  defp spawn_stt_task(wav_bin, seq, seg_meta, state, mode) do
    ws_pid = self()
    callers = state.callers
    stt_opts = state.stt_opts
    vp_opts = state.voiceprint_opts

    Task.start(fn ->
      Process.put(:"$callers", callers)

      obs_task =
        Task.async(fn ->
          Process.put(:"$callers", callers)
          Speakers.observe_audio(wav_bin, vp_opts)
        end)

      res = WhisperClient.transcribe(wav_bin, stt_opts)

      audio_obs =
        case Task.yield(obs_task, 250) do
          {:ok, obs} ->
            obs

          _ ->
            Task.shutdown(obs_task, :brutal_kill)
            AcousticFeatures.analyze_binary(wav_bin) |> Map.put(:voiceprint, nil)
        end

      case mode do
        :v3 ->
          send(ws_pid, {:stt_segment_result, seq, res, audio_obs, seg_meta})

        :v2 ->
          send(ws_pid, {:audio_obs_result, seq, audio_obs})
          send(ws_pid, {:stt_result, seq, res})
      end
    end)
  end

  defp reply_with_pushes([], state), do: {:ok, state}
  defp reply_with_pushes([single], state), do: {:push, single, state}
  defp reply_with_pushes(pushes, state), do: {:push, pushes, state}

  defp safe_identify_speaker(kitt_id, text, audio_obs, callers) do
    try do
      Process.put(:"$callers", callers)
      Speakers.identify_and_learn(kitt_id, text, audio_obs)
    rescue
      e ->
        Logger.warning("TalkerSocket speaker ID skipped: #{inspect(e)}")
        nil
    end
  end

  defp maybe_put_speaker_opt(opts, %{name: name, confidence: :high}) when is_binary(name) do
    Keyword.put_new(opts, :speaker, name)
  end

  defp maybe_put_speaker_opt(opts, _), do: opts

  defp schedule_coalesce_timer(state, delay_ms) do
    state = cancel_hold_timer(state)
    ref = Process.send_after(self(), :flush_coalesced_turn, max(1, delay_ms))
    %{state | hold_timer_ref: ref}
  end

  defp arm_active_speech_watchdog(state) do
    state = cancel_hold_timer(state)
    watchdog_ms = TurnCoalescer.active_speech_watchdog_ms(state.coalescer_opts)
    ref = Process.send_after(self(), :active_speech_watchdog_expired, watchdog_ms)
    %{state | hold_timer_ref: ref}
  end

  defp arm_hold_timer(%{hold_timer_ref: ref} = state) when is_reference(ref), do: state

  defp arm_hold_timer(state) do
    ref = Process.send_after(self(), :flush_held_timeout, state.hold_timeout_ms)
    %{state | hold_timer_ref: ref}
  end

  defp cancel_hold_timer(%{hold_timer_ref: ref} = state) when is_reference(ref) do
    Process.cancel_timer(ref)
    %{state | hold_timer_ref: nil}
  end

  defp cancel_hold_timer(state), do: state

  defp parse_non_neg_int(v, _default) when is_integer(v) and v >= 0, do: v
  defp parse_non_neg_int(_, default), do: default

  defp parse_pos_int(v, _default) when is_integer(v) and v > 0, do: v
  defp parse_pos_int(_, default), do: default

  defp drain_pending_queue(kitt_id) do
    case Queue.dequeue(kitt_id) do
      %Content{audio_path: audio_path} = content
      when is_binary(audio_path) and audio_path != "" ->
        payload =
          Jason.encode!(%{
            type: "talk",
            id: content.id,
            action: content.action,
            message: content.message,
            mood: content.mood,
            audio_path: content.audio_path,
            is_last: true
          })

        send(self(), {:ws_push, payload})
        drain_pending_queue(kitt_id)

      _ ->
        :ok
    end
  end
end
