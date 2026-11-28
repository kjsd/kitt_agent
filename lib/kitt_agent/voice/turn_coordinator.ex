defmodule KittAgent.Voice.TurnCoordinator do
  @moduledoc """
  Per-Kitt voice turn coordinator implementing **Stage 2 Utterance Coalescing**:

  - If a child pauses mid-command (`"前に1メートル進んで…"` -> `"...右に90度曲がって！"`),
    and Turn 1 is still in the LLM/TTS thinking phase (`first_audio_started? == false`
    within `@coalesce_window_ms`), `TurnCoordinator` cooperatively aborts Turn 1 via
    `TurnBarrier.try_cancel/1` (`:atomics` CAS, zero `Postgrex` process kills!) and
    re-runs a single merged turn (`"前に1メートル進んで 右に90度曲がって！"`).
  - Guarantees mBot2 never receives split/duplicate `SystemAction` programs from a
    hesitant utterance.
  - If Kitt has already started speaking Turn 1 out loud (`:already_committed`), queues
    and coalesces follow-up utterances cleanly for the next turn.
  """
  use GenServer

  alias KittAgent.{Kitts, SystemActions, Talks}
  alias KittAgent.Voice.TurnBarrier

  require Logger

  @coalesce_window_ms 6_000

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Submits a recognized user utterance for `kitt_id`.
  Returns `{:ok, :started | :coalesced | :queued | :ignored}`.
  """
  def submit_utterance(kitt_id, text, opts \\ []) when is_binary(kitt_id) do
    trimmed = String.trim(to_string(text || ""))

    if trimmed == "" do
      {:ok, :ignored}
    else
      callers =
        Keyword.get_lazy(opts, :callers, fn -> [self() | Process.get(:"$callers", [])] end)

      GenServer.call(__MODULE__, {:submit_utterance, kitt_id, trimmed, callers, opts}, 10_000)
    end
  end

  @doc """
  Cooperatively cancels an in-flight turn for `kitt_id` if audio has not started yet.
  """
  def cancel_if_thinking(kitt_id) when is_binary(kitt_id) do
    GenServer.call(__MODULE__, {:cancel_if_thinking, kitt_id})
  end

  @doc """
  Returns current per-Kitt coordinator state (for diagnostics and tests).
  """
  def get_state(kitt_id) when is_binary(kitt_id) do
    GenServer.call(__MODULE__, {:get_state, kitt_id})
  end

  @impl true
  def init(_opts) do
    {:ok, %{kitts: %{}}}
  end

  @impl true
  def handle_call({:get_state, kitt_id}, _from, state) do
    {:reply, Map.get(state.kitts, kitt_id, %{active: nil, queued: nil}), state}
  end

  @impl true
  def handle_call({:cancel_if_thinking, kitt_id}, _from, state) do
    entry = Map.get(state.kitts, kitt_id, %{active: nil, queued: nil})

    case entry.active do
      %{barrier: barrier, ref: ref} ->
        case TurnBarrier.try_cancel(barrier) do
          :ok ->
            Process.demonitor(ref, [:flush])
            SystemActions.set_thinking(kitt_id, false)
            next_entry = %{entry | active: nil}
            {:reply, :cancelled, put_in(state, [:kitts, kitt_id], next_entry)}

          :already_committed ->
            {:reply, :already_committed, state}
        end

      nil ->
        {:reply, :idle, state}
    end
  end

  @impl true
  def handle_call({:submit_utterance, kitt_id, text, callers, opts}, _from, state) do
    entry = Map.get(state.kitts, kitt_id, %{active: nil, queued: nil})
    now = System.monotonic_time(:millisecond)
    coalesce_window = Keyword.get(opts, :coalesce_window_ms, @coalesce_window_ms)

    case entry.active do
      nil ->
        Talks.broadcast_ws(kitt_id, %{type: "stt", text: text})
        active = launch_turn(kitt_id, text, callers, opts, now)
        next_entry = %{entry | active: active}
        {:reply, {:ok, :started}, put_in(state, [:kitts, kitt_id], next_entry)}

      %{barrier: barrier, ref: old_ref, text: prev_text, started_at_ms: started_at} ->
        if now - started_at < coalesce_window and TurnBarrier.try_cancel(barrier) == :ok do
          # Turn 1 had not spoken yet -> cooperatively aborted! Merge into single turn!
          Process.demonitor(old_ref, [:flush])
          merged_text = join_utterances(prev_text, text)

          Logger.info(
            "🔗 TurnCoordinator: Coalesced split utterance for Kitt #{kitt_id}: #{inspect(prev_text)} + #{inspect(text)} -> #{inspect(merged_text)}"
          )

          Talks.broadcast_ws(kitt_id, %{type: "stt", text: merged_text})
          active = launch_turn(kitt_id, merged_text, callers, opts, now)
          next_entry = %{entry | active: active}
          {:reply, {:ok, :coalesced}, put_in(state, [:kitts, kitt_id], next_entry)}
        else
          # Turn 1 already started speaking -> queue (and coalesce any already-queued text)
          next_queued =
            case entry.queued do
              nil ->
                Talks.broadcast_ws(kitt_id, %{type: "stt", text: text})
                %{text: text, callers: callers, opts: opts}

              %{text: q_text} ->
                merged_q = join_utterances(q_text, text)
                Talks.broadcast_ws(kitt_id, %{type: "stt", text: merged_q})
                %{text: merged_q, callers: callers, opts: opts}
            end

          next_entry = %{entry | queued: next_queued}
          {:reply, {:ok, :queued}, put_in(state, [:kitts, kitt_id], next_entry)}
        end
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case find_kitt_by_active_ref(state.kitts, ref) do
      nil ->
        {:noreply, state}

      {kitt_id, entry} ->
        case entry.queued do
          nil ->
            next_entry = %{entry | active: nil}
            {:noreply, put_in(state, [:kitts, kitt_id], next_entry)}

          %{text: q_text, callers: q_callers, opts: q_opts} ->
            now = System.monotonic_time(:millisecond)
            active = launch_turn(kitt_id, q_text, q_callers, q_opts, now)
            next_entry = %{active: active, queued: nil}
            {:noreply, put_in(state, [:kitts, kitt_id], next_entry)}
        end
    end
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp find_kitt_by_active_ref(kitts_map, ref) do
    Enum.find(kitts_map, fn {_kitt_id, entry} ->
      match?(%{ref: ^ref}, entry.active)
    end)
  end

  defp launch_turn(kitt_id, text, callers, opts, now) do
    barrier = TurnBarrier.new(kitt_id)
    talk_fun = Keyword.get(opts, :talk_fun, &KittAgent.talk/3)

    talk_opts =
      opts
      |> Keyword.drop([:talk_fun, :callers, :coalesce_window_ms])
      |> Keyword.put(:turn_barrier, barrier)

    {:ok, pid} =
      Task.start(fn ->
        Process.put(:"$callers", callers)

        case Kitts.get_cached_kitt(kitt_id) do
          nil ->
            TurnBarrier.finish(barrier)
            SystemActions.set_thinking(kitt_id, false)
            Logger.warning("TurnCoordinator: Kitt #{kitt_id} not found")

          kitt ->
            case talk_fun.(kitt, text, talk_opts) do
              {:error, :cancelled} ->
                :ok

              {:error, reason} ->
                SystemActions.set_thinking(kitt_id, false)

                Logger.error(
                  "TurnCoordinator: Turn failed for Kitt #{kitt_id}: #{inspect(reason)}"
                )

              _ok ->
                :ok
            end
        end
      end)

    ref = Process.monitor(pid)

    %{
      ref: ref,
      pid: pid,
      text: text,
      barrier: barrier,
      started_at_ms: now
    }
  end

  defp join_utterances(a, b) do
    String.trim(a) <> " " <> String.trim(b)
  end
end
