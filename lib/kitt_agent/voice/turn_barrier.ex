defmodule KittAgent.Voice.TurnBarrier do
  @moduledoc """
  Lock-free `:atomics` + lightweight per-turn `Agent` coordinator that enforces two
  hard real-time invariants for `KittAgent`:

  1. **Postgrex-Safe Cooperative Cancellation**:
     Uses `:atomics.compare_exchange/4` (`0 = :thinking` -> `1 = :cancelled` vs `2 = :committed`)
     so `TurnCoordinator` can coalesce split child utterances *before* the first audio slice is
     spoken without ever calling `Task.Supervisor.terminate_child/2` (`:kill`), keeping checked-out
     Postgrex / Ecto SQL Sandbox connections 100% intact.

  2. **Simultaneous Speech × Physical Action Sync Barrier**:
     Fires `SystemActions.Queue.enqueue/2` (for `SystemAction`) or `SystemActions.enqueue_talk_led/2`
     (for `Talk`) at the exact instant BOTH `first_audio_started?` (`chunk_idx == 0, sub_idx == 0`)
     AND `meta_persisted?` (`---META---` decoded & saved to DB) are satisfied—guaranteeing
     at-most-once robot execution and never blocking `SystemAction` behind `talk_led`.
  """

  alias KittAgent.Datasets.Content
  alias KittAgent.{SystemActions, Talks}

  require Content

  defstruct [:turn_id, :kitt_id, :atomics, :agent_pid, :started_at_ms]

  @type t :: %__MODULE__{
          turn_id: pos_integer(),
          kitt_id: String.t(),
          atomics: :atomics.atomics_ref(),
          agent_pid: pid() | nil,
          started_at_ms: integer()
        }

  # Slot 1: turn gate (0 = thinking, 1 = cancelled, 2 = committed)
  @slot_gate 1
  # Slot 2: SystemAction dispatch guard (0 = pending, 1 = dispatched)
  @slot_action_dispatched 2

  def new(kitt_id) when is_binary(kitt_id) do
    atomics = :atomics.new(2, signed: false)

    {:ok, agent_pid} =
      Agent.start(fn ->
        %{
          audio_started?: false,
          mood_sent?: false,
          meta_content: nil,
          pending_talk_led_durs: []
        }
      end)

    %__MODULE__{
      turn_id: System.unique_integer([:positive, :monotonic]),
      kitt_id: kitt_id,
      atomics: atomics,
      agent_pid: agent_pid,
      started_at_ms: System.monotonic_time(:millisecond)
    }
  end

  @doc """
  Attempts to cooperatively cancel the turn before audio playback has started.
  Returns `:ok` if cancelled, or `:already_committed` if Kitt already began speaking.
  """
  def try_cancel(%__MODULE__{atomics: ref, agent_pid: pid}) do
    case :atomics.compare_exchange(ref, @slot_gate, 0, 1) do
      :ok ->
        stop_agent(pid)
        :ok

      1 ->
        :ok

      2 ->
        :already_committed
    end
  end

  def aborted?(%__MODULE__{atomics: ref}), do: :atomics.get(ref, @slot_gate) == 1
  def aborted?(_), do: false

  def committed?(%__MODULE__{atomics: ref}), do: :atomics.get(ref, @slot_gate) == 2
  def committed?(_), do: false

  @doc """
  Atomically transitions the turn gate from `:thinking` (`0`) to `:committed` (`2`),
  or throws `:turn_aborted` if the turn was cancelled (`1`).
  """
  def commit_or_abort!(%__MODULE__{atomics: ref}) do
    case :atomics.compare_exchange(ref, @slot_gate, 0, 2) do
      :ok -> :ok
      2 -> :ok
      1 -> throw(:turn_aborted)
    end
  end

  def commit_or_abort!(_), do: :ok

  @doc """
  Invoked on the very first outgoing PCM slice (`sub_idx == 0`) of each TTS chunk.
  - Atomically commits the turn (or aborts via `throw(:turn_aborted)` if cancelled).
  - Clears `thinking` LED immediately.
  - Emits `talk_meta` over v2 WebSocket strictly before the first `0x02` binary PCM frame.
  - Triggers `SystemAction` or `talk_led` if `meta_content` has already been persisted.
  """
  def on_subchunk_zero(barrier, kitt_id, mood, chunk_idx, chunk_text, v2_connected?) do
    est_dur = estimate_speech_duration_sec(chunk_text)

    if is_binary(kitt_id) and is_binary(chunk_text) do
      KittAgent.Speakers.record_kitt_tts_utterance(kitt_id, chunk_text, round(est_dur * 1000))
    end

    case barrier do
      nil ->
        SystemActions.set_thinking(kitt_id, false)

        if v2_connected? and chunk_idx == 0 do
          Talks.broadcast_ws(
            kitt_id,
            %{type: "talk_meta", mood: mood || "neutral"},
            only_version: 2
          )
        end

        est_dur

      %__MODULE__{agent_pid: pid} = b ->
        commit_or_abort!(b)
        SystemActions.set_thinking(kitt_id, false)

        {send_meta?, action_effect} =
          safe_update_agent(pid, {false, :none}, fn st ->
            send_meta = v2_connected? and not st.mood_sent?
            base_st = %{st | audio_started?: true, mood_sent?: st.mood_sent? or send_meta}

            case st.meta_content do
              nil ->
                {{send_meta, :hold},
                 %{base_st | pending_talk_led_durs: [est_dur | st.pending_talk_led_durs]}}

              %Content{action: action} = c when action == Content.action_system() ->
                {{send_meta, {:system_action, c}}, %{base_st | pending_talk_led_durs: []}}

              %Content{} ->
                {{send_meta, {:talk_led, est_dur}}, base_st}
            end
          end)

        if send_meta? do
          Talks.broadcast_ws(
            kitt_id,
            %{type: "talk_meta", mood: mood || "neutral"},
            only_version: 2
          )
        end

        case action_effect do
          {:system_action, %Content{} = c} ->
            if claim_system_action_dispatch?(b) do
              SystemActions.Queue.enqueue(kitt_id, c)
            end

          {:talk_led, dur} ->
            SystemActions.enqueue_talk_led(kitt_id, dur)

          _ ->
            :ok
        end

        est_dur
    end
  end

  @doc """
  Invoked by `OpenRouter.talk` immediately after `---META---` is decoded and `%Content{}`
  is persisted to Postgres. If audio sub-chunk 0 has already started playing, immediately
  dispatches `SystemAction` (or buffered `talk_led` durations) without waiting for full TTS!
  """
  def notify_meta_persisted(%__MODULE__{agent_pid: pid} = barrier, kitt_id, %Content{} = content) do
    if aborted?(barrier) do
      :aborted
    else
      effect =
        safe_update_agent(pid, :none, fn st ->
          next_st = %{st | meta_content: content}

          if st.audio_started? do
            if content.action == Content.action_system() do
              {{:system_action, content}, %{next_st | pending_talk_led_durs: []}}
            else
              durs = Enum.reverse(st.pending_talk_led_durs)
              {{:talk_leds, durs}, %{next_st | pending_talk_led_durs: []}}
            end
          else
            {:wait_for_audio, next_st}
          end
        end)

      case effect do
        {:system_action, %Content{} = c} ->
          if claim_system_action_dispatch?(barrier) do
            SystemActions.Queue.enqueue(kitt_id, c)
          end

          :dispatched

        {:talk_leds, durs} ->
          Enum.each(durs, &SystemActions.enqueue_talk_led(kitt_id, &1))
          :dispatched

        other ->
          other
      end
    end
  end

  def notify_meta_persisted(_, _kitt_id, _content), do: :noop

  @doc """
  Atomically claims the right to enqueue `SystemAction` to `SystemActions.Queue`.
  Returns `true` at most once per non-cancelled turn.
  """
  def claim_system_action_dispatch?(%__MODULE__{atomics: ref} = barrier) do
    not aborted?(barrier) and :atomics.compare_exchange(ref, @slot_action_dispatched, 0, 1) == :ok
  end

  def claim_system_action_dispatch?(nil), do: true

  def finish(%__MODULE__{agent_pid: pid}) do
    stop_agent(pid)
  end

  def finish(_), do: :ok

  def estimate_speech_duration_sec(text) when is_binary(text) do
    char_count = String.length(String.trim(text))

    (char_count * 0.15)
    |> Float.round(1)
    |> max(1.0)
  end

  def estimate_speech_duration_sec(_), do: 1.0

  defp safe_update_agent(pid, fallback, fun) when is_pid(pid) do
    if Process.alive?(pid) do
      try do
        Agent.get_and_update(pid, fun, 2_000)
      catch
        :exit, _ -> fallback
      end
    else
      fallback
    end
  end

  defp safe_update_agent(_, fallback, _fun), do: fallback

  defp stop_agent(pid) when is_pid(pid) do
    if Process.alive?(pid) do
      try do
        Agent.stop(pid, :normal, 1_000)
      catch
        :exit, _ -> :ok
      end
    end

    :ok
  end

  defp stop_agent(_), do: :ok
end
