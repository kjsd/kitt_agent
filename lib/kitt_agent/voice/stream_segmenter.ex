defmodule KittAgent.Voice.StreamSegmenter do
  @moduledoc """
  Server-side continuous PCM stream segmenter for `kitt_talker` Protocol v3 (`0x03` frames).

  Wire format:
      <<0x03, flags::unsigned-8, max_prob_u8::unsigned-8, max_rms_u16::unsigned-big-16, pcm::binary>>

  Flags:
    - `0x01`: `dtx_reset` — client woke from DTX silence; clear stale pre-roll.
    - `0x02`: `speaker_playing` — device speaker was outputting Kitt's TTS waveform during this frame.
    - `0x04`: `beep_playing` — client ACK/NACK beep tone was playing; suppress start trigger so the
              beep itself never falsely starts a new speech segment.

  Design Goals:
    1. **Zero Clipped Beginnings**: Maintains a 10-chunk (~960ms) rolling pre-roll buffer in RAM
       without weakening the near-field RMS gate (`start_rms`, configurable via `Configs` `"vad_start_rms"`).
    2. **Consonant-Tolerant Sliding Start Gate**: Triggers when `2` of the last `3` chunks (~288ms)
       exceed `start_prob` and `start_rms`, preventing Japanese voiceless consonants (`k`, `s`, `t`, `っ`)
       from resetting onset.
    3. **Clean Utterance Slicing**: Slices after `9` non-voice chunks (~864ms) while `TurnCoalescer`
       handles multi-clause child speech and `0ms` emergency mBot2 commands downstream.
  """

  import Bitwise

  @frame_tag 0x03
  @flag_dtx_reset 0x01
  @flag_speaker_playing 0x02
  @flag_beep_playing 0x04

  @default_sample_rate 16_000
  # 60 seconds safety cap @ 16kHz 16-bit mono
  @default_max_segment_bytes 1_920_000

  defstruct sample_rate: @default_sample_rate,
            pre_roll_max_chunks: 10,
            start_window_size: 3,
            start_hits_required: 2,
            start_prob: 0.54,
            end_prob: 0.35,
            start_rms: 550.0,
            speaker_start_rms: 620.0,
            continue_rms: 240.0,
            silence_tail_chunks: 9,
            min_voiced_chunks: 2,
            max_segment_bytes: @default_max_segment_bytes,
            pre_roll: :queue.new(),
            pre_roll_len: 0,
            recent_voice_flags: [],
            speaking?: false,
            chunks_rev: [],
            total_bytes: 0,
            voiced_chunks: 0,
            silence_chunks: 0,
            speaker_overlap_chunks: 0

  @type segment_meta :: %{
          sample_rate: pos_integer(),
          pcm_bytes: non_neg_integer(),
          duration_ms: non_neg_integer(),
          voiced_chunks: non_neg_integer(),
          speaker_overlap?: boolean()
        }

  @type feed_event :: :started | {:segment, binary(), segment_meta()} | :aborted
  @type t :: %__MODULE__{}

  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    opts =
      if Keyword.has_key?(opts, :start_rms) do
        opts
      else
        case configured_start_rms() do
          rms when is_float(rms) ->
            opts
            |> Keyword.put(:start_rms, rms)
            |> Keyword.put_new(:speaker_start_rms, rms + 70.0)

          _ ->
            opts
        end
      end

    struct!(__MODULE__, opts)
  end

  @doc """
  Parses a tagged `0x03` binary frame or a raw 4-byte-header payload.
  """
  def parse_frame(<<@frame_tag, rest::binary>>), do: parse_payload(rest)
  def parse_frame(_), do: :error

  def parse_payload(<<flags::unsigned-8, prob_u8::unsigned-8, rms_u16::unsigned-big-16, pcm::binary>>)
      when byte_size(pcm) > 0 do
    {:ok,
     %{
       dtx_reset?: (flags &&& @flag_dtx_reset) != 0,
       speaker_playing?: (flags &&& @flag_speaker_playing) != 0,
       beep_playing?: (flags &&& @flag_beep_playing) != 0,
       prob: prob_u8 / 255.0,
       rms: rms_u16 * 1.0,
       pcm: pcm
     }}
  end

  def parse_payload(_), do: :error

  @doc """
  Encodes a Protocol v3 `0x03` binary frame (for tests and loopback).
  """
  @spec encode_frame(binary(), keyword()) :: binary()
  def encode_frame(pcm, opts \\ []) when is_binary(pcm) do
    dtx_reset? = Keyword.get(opts, :dtx_reset, false)
    speaker_playing? = Keyword.get(opts, :speaker_playing, false)
    beep_playing? = Keyword.get(opts, :beep_playing, false)
    prob = Keyword.get(opts, :prob, 0.0) |> max(0.0) |> min(1.0)
    rms = Keyword.get(opts, :rms, 0.0) |> max(0.0) |> min(32_767.0)

    flags =
      if(dtx_reset?, do: @flag_dtx_reset, else: 0) |||
        if(speaker_playing?, do: @flag_speaker_playing, else: 0) |||
        if(beep_playing?, do: @flag_beep_playing, else: 0)

    prob_u8 = round(prob * 255.0)
    rms_u16 = round(rms)

    <<@frame_tag, flags::unsigned-8, prob_u8::unsigned-8, rms_u16::unsigned-big-16, pcm::binary>>
  end

  @doc """
  Feeds a tagged `0x03` frame into the segmenter and returns `{next_state, events}`.
  """
  @spec feed_frame(t(), binary()) :: {t(), [feed_event()]}
  def feed_frame(%__MODULE__{} = state, raw_frame) when is_binary(raw_frame) do
    case parse_frame(raw_frame) do
      {:ok, frame} -> feed_parsed(state, frame)
      :error -> {state, []}
    end
  end

  @doc """
  Feeds an already-untagged payload (`<<flags, prob, rms, pcm>>`) into the segmenter.
  """
  @spec feed_payload(t(), binary()) :: {t(), [feed_event()]}
  def feed_payload(%__MODULE__{} = state, payload) when is_binary(payload) do
    case parse_payload(payload) do
      {:ok, frame} -> feed_parsed(state, frame)
      :error -> {state, []}
    end
  end

  @doc """
  Flushes any active speech segment immediately when the client enters DTX idle silence.
  """
  @spec flush_on_dtx_idle(t()) :: {t(), [feed_event()]}
  def flush_on_dtx_idle(%__MODULE__{speaking?: false} = state) do
    {%{state | recent_voice_flags: []}, []}
  end

  def flush_on_dtx_idle(%__MODULE__{speaking?: true} = state) do
    finalize_active_segment(state)
  end

  @spec reset(t()) :: t()
  def reset(%__MODULE__{} = state) do
    %{
      state
      | pre_roll: :queue.new(),
        pre_roll_len: 0,
        recent_voice_flags: [],
        speaking?: false,
        chunks_rev: [],
        total_bytes: 0,
        voiced_chunks: 0,
        silence_chunks: 0,
        speaker_overlap_chunks: 0
    }
  end

  # -- Internal Transitions --

  defp feed_parsed(%__MODULE__{speaking?: false} = state, frame) do
    state =
      if frame.dtx_reset? do
        %{state | pre_roll: :queue.new(), pre_roll_len: 0, recent_voice_flags: []}
      else
        state
      end

    eff_start_rms = if frame.speaker_playing?, do: state.speaker_start_rms, else: state.start_rms

    # Never trigger speech onset from the client's own ACK/NACK beep tone
    is_voice? =
      not frame.beep_playing? and
        frame.prob >= state.start_prob and
        frame.rms >= eff_start_rms

    state = push_pre_roll(state, {frame.pcm, frame.speaker_playing?})

    recent =
      [is_voice? | state.recent_voice_flags]
      |> Enum.take(state.start_window_size)

    voice_hits = Enum.count(recent, & &1)

    if is_voice? and voice_hits >= state.start_hits_required do
      pre_items = :queue.to_list(state.pre_roll)
      pre_chunks_rev = pre_items |> Enum.map(&elem(&1, 0)) |> Enum.reverse()
      pre_bytes = Enum.reduce(pre_chunks_rev, 0, fn b, acc -> acc + byte_size(b) end)
      pre_overlap = Enum.count(pre_items, fn {_b, spk?} -> spk? end)

      next_state = %{
        state
        | pre_roll: :queue.new(),
          pre_roll_len: 0,
          recent_voice_flags: [],
          speaking?: true,
          chunks_rev: pre_chunks_rev,
          total_bytes: pre_bytes,
          voiced_chunks: voice_hits,
          silence_chunks: 0,
          speaker_overlap_chunks: pre_overlap
      }

      {next_state, [:started]}
    else
      {%{state | recent_voice_flags: recent}, []}
    end
  end

  defp feed_parsed(%__MODULE__{speaking?: true} = state, frame) do
    is_voice? = not frame.beep_playing? and frame.prob >= state.end_prob and frame.rms >= state.continue_rms

    new_chunks_rev = [frame.pcm | state.chunks_rev]
    new_bytes = state.total_bytes + byte_size(frame.pcm)
    new_voiced = if is_voice?, do: state.voiced_chunks + 1, else: state.voiced_chunks
    new_silence = if is_voice?, do: 0, else: state.silence_chunks + 1

    new_overlap =
      if frame.speaker_playing?,
        do: state.speaker_overlap_chunks + 1,
        else: state.speaker_overlap_chunks

    updated = %{
      state
      | chunks_rev: new_chunks_rev,
        total_bytes: new_bytes,
        voiced_chunks: new_voiced,
        silence_chunks: new_silence,
        speaker_overlap_chunks: new_overlap
    }

    if new_silence >= state.silence_tail_chunks or new_bytes >= state.max_segment_bytes do
      finalize_active_segment(updated)
    else
      {updated, []}
    end
  end

  defp finalize_active_segment(%__MODULE__{} = state) do
    pcm_chunks = Enum.reverse(state.chunks_rev)
    total_bytes = state.total_bytes
    voiced_chunks = state.voiced_chunks
    speaker_overlap? = state.speaker_overlap_chunks > 0
    sr = state.sample_rate

    clean_state = reset(state)

    if voiced_chunks >= state.min_voiced_chunks and total_bytes > 0 do
      wav = build_pcm16_wav(pcm_chunks, total_bytes, sr)
      duration_ms = div(total_bytes * 1000, sr * 2)

      meta = %{
        sample_rate: sr,
        pcm_bytes: total_bytes,
        duration_ms: duration_ms,
        voiced_chunks: voiced_chunks,
        speaker_overlap?: speaker_overlap?
      }

      {clean_state, [{:segment, wav, meta}]}
    else
      {clean_state, [:aborted]}
    end
  end

  defp push_pre_roll(%__MODULE__{} = state, item) do
    {q, len} =
      if state.pre_roll_len >= state.pre_roll_max_chunks do
        {{:value, _dropped}, trimmed} = :queue.out(state.pre_roll)
        {trimmed, state.pre_roll_len - 1}
      else
        {state.pre_roll, state.pre_roll_len}
      end

    %{state | pre_roll: :queue.in(item, q), pre_roll_len: len + 1}
  end

  defp configured_start_rms do
    try do
      case KittAgent.Configs.get_config("vad_start_rms") do
        val when is_binary(val) ->
          case Float.parse(String.trim(val)) do
            {f, _} when f >= 100.0 and f <= 5_000.0 -> f
            _ -> nil
          end

        _ ->
          nil
      end
    rescue
      _ -> nil
    end
  end

  @doc false
  def build_pcm16_wav(chunks, pcm_size, sample_rate \\ @default_sample_rate) do
    riff_size = 36 + pcm_size
    byte_rate = sample_rate * 2

    header =
      <<"RIFF", riff_size::little-unsigned-32, "WAVE", "fmt ", 16::little-unsigned-32,
        1::little-unsigned-16, 1::little-unsigned-16, sample_rate::little-unsigned-32,
        byte_rate::little-unsigned-32, 2::little-unsigned-16, 16::little-unsigned-16, "data",
        pcm_size::little-unsigned-32>>

    IO.iodata_to_binary([header | chunks])
  end
end
