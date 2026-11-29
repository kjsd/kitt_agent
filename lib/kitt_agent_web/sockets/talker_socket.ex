defmodule KittAgentWeb.TalkerSocket do
  @moduledoc """
  WebSocket handler (`GET /kitts/:id/ws` and `GET /kitts/:id/ws?v=2`) for `kitt_talker` clients.

  - **Protocol v1 (default)**: Backward-compatible JSON `talk_chunk` / `talk_complete` push.
  - **Protocol v2 (`?v=2`)**:
    - Upstream: `audio_stream_start` / `audio_stream_commit` / `audio_stream_abort` text JSON +
      `<<0x01, seq::unsigned-big-32, pcm_s16le::binary>>` binary PCM frames (capped at 20s / 640KB).
    - Stage 1 Utterance Coalescing: Holds completed STT text while `vad_active == true` (or another
      STT chunk is in flight) with an 8-second safety valve, merging split child speech before
      submitting to `KittAgent.Voice.TurnCoordinator`.
    - Downstream: `stt` / `talk_meta` / `talk_complete` / `audio_interrupt` text JSON +
      `<<0x02, chunk_index::unsigned-big-32, sample_rate::unsigned-big-32, pcm_s16le::binary>>`
      real-time 80ms PCM sub-chunks.
  """
  @behaviour WebSock

  alias KittAgent.{ContextCache, Speakers, Talks}
  alias KittAgent.Datasets.Content
  alias KittAgent.Talks.Queue
  alias KittAgent.Voice.{AcousticFeatures, TurnCoordinator, WhisperClient}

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

    # Drain any pending talks that were enqueued prior to WebSocket connection
    drain_pending_queue(kitt_id)

    state = %{
      kitt_id: kitt_id,
      protocol_version: protocol_version,
      vad_active: false,
      stream_seq: nil,
      stream_sample_rate: 16_000,
      pcm_chunks_rev: [],
      pcm_bytes: 0,
      in_flight_stt: 0,
      held_utterances: [],
      held_audio_obs: nil,
      hold_timer_ref: nil,
      hold_timeout_ms: Map.get(opts, :hold_timeout_ms, @default_hold_timeout_ms),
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

  def handle_in({text, _opts}, state) when is_binary(text) do
    case Jason.decode(text) do
      {:ok, %{"type" => "ping"}} ->
        {:push, {:text, ~s({"type":"pong"})}, state}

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
          ws_pid = self()
          seq = state.stream_seq || 0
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

            send(ws_pid, {:audio_obs_result, seq, audio_obs})
            send(ws_pid, {:stt_result, seq, res})
          end)

          next_state = %{
            state
            | vad_active: false,
              pcm_chunks_rev: [],
              pcm_bytes: 0,
              in_flight_stt: state.in_flight_stt + 1
          }

          {:ok, next_state}
        else
          next_state =
            %{state | vad_active: false, pcm_chunks_rev: [], pcm_bytes: 0}
            |> maybe_flush_or_hold()

          {:ok, next_state}
        end

      {:ok, %{"type" => "audio_stream_abort"}} ->
        next_state =
          %{state | vad_active: false, pcm_chunks_rev: [], pcm_bytes: 0}
          |> maybe_flush_or_hold()

        {:ok, next_state}

      {:ok, %{"type" => "barge_in"}} ->
        _ = TurnCoordinator.cancel_if_thinking(state.kitt_id)
        {:ok, state}

      _ ->
        {:ok, state}
    end
  end

  @impl true
  def handle_info({:audio_obs_result, _seq, audio_obs}, state) do
    merged_obs = Speakers.prefer_richer_audio_obs(state.held_audio_obs, audio_obs)
    {:ok, %{state | held_audio_obs: merged_obs}}
  end

  def handle_info({:stt_result, seq, stt_res}, state) do
    in_flight = max(0, state.in_flight_stt - 1)

    recognized =
      case stt_res do
        {:ok, text} when is_binary(text) -> String.trim(text)
        _ -> ""
      end

    held =
      if recognized != "" do
        state.held_utterances ++ [recognized]
      else
        state.held_utterances
      end

    next_state =
      %{state | in_flight_stt: in_flight, held_utterances: held}
      |> maybe_flush_or_hold()

    if recognized == "" and in_flight == 0 and next_state.held_utterances == [] and
         not next_state.vad_active do
      msg = Jason.encode!(%{type: "stt_ignored", seq: seq})
      {:push, {:text, msg}, %{next_state | held_audio_obs: nil}}
    else
      {:ok, next_state}
    end
  end

  def handle_info(:flush_held_timeout, state) do
    next_state =
      %{state | hold_timer_ref: nil, vad_active: false}
      |> flush_held_utterances_now()

    {:ok, next_state}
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

  defp maybe_flush_or_hold(%{held_utterances: []} = state) do
    cancel_hold_timer(state)
  end

  defp maybe_flush_or_hold(%{vad_active: vad_active, in_flight_stt: in_flight} = state)
       when vad_active or in_flight > 0 do
    arm_hold_timer(state)
  end

  defp maybe_flush_or_hold(state) do
    flush_held_utterances_now(state)
  end

  defp flush_held_utterances_now(%{held_utterances: []} = state) do
    state |> cancel_hold_timer() |> Map.put(:held_audio_obs, nil)
  end

  defp flush_held_utterances_now(%{held_utterances: phrases} = state) do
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
    %{state | held_utterances: [], held_audio_obs: nil}
  end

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
