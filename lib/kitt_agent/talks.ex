defmodule KittAgent.Talks do
  use Supervisor

  alias KittAgent.Datasets.Content

  def start_link(_), do: Supervisor.start_link(__MODULE__, [], name: __MODULE__)

  @impl true
  def init(_) do
    children = [
      {DynamicSupervisor, name: KittAgent.Talks.Supervisor, strategy: :one_for_one},
      {Registry, keys: :unique, name: KittAgent.Talks.Registry},
      {Registry, keys: :duplicate, name: KittAgent.Talks.WSRegistry}
    ]

    Supervisor.init(children, strategy: :one_for_all)
  end

  @doc """
  Registers the calling WebSocket process to receive real-time talk/audio events for `kitt_id`.
  `protocol_version` is `1` (legacy JSON/WAV), `2` (binary PCM bucket-relay), or `3` (server-side VAD DTX stream).
  """
  def register_ws(kitt_id, protocol_version \\ 1)
      when is_binary(kitt_id) and protocol_version in [1, 2, 3] do
    Registry.register(KittAgent.Talks.WSRegistry, kitt_id, protocol_version)
  end

  @doc """
  Returns true if at least one WebSocket client (`kitt_talker`) is currently connected for `kitt_id`.
  """
  def ws_connected?(kitt_id) when is_binary(kitt_id) do
    lookup_ws_entries(kitt_id) != []
  end

  def ws_connected?(_), do: false

  @doc """
  Returns true if at least one protocol `v>=2` binary PCM WebSocket client is connected for `kitt_id`.
  """
  def ws_v2_connected?(kitt_id) when is_binary(kitt_id) do
    Enum.any?(lookup_ws_entries(kitt_id), fn {_pid, val} -> val >= 2 end)
  end

  def ws_v2_connected?(_), do: false

  @doc """
  Returns true if at least one legacy `v=1` WebSocket client is connected for `kitt_id`.
  """
  def ws_v1_connected?(kitt_id) when is_binary(kitt_id) do
    Enum.any?(lookup_ws_entries(kitt_id), fn {_pid, val} -> val < 2 end)
  end

  def ws_v1_connected?(_), do: false

  @doc """
  Broadcasts a map payload as JSON to connected WebSocket clients for `kitt_id`.
  Supports `only_version: 1 | 2 | 3` option (`2` targets all binary PCM clients `v >= 2`).
  Returns `true` if delivered to >= 1 socket.
  """
  def broadcast_ws(kitt_id, payload, opts \\ [])

  def broadcast_ws(kitt_id, payload, opts) when is_binary(kitt_id) and is_map(payload) do
    only_version = Keyword.get(opts, :only_version)

    entries =
      lookup_ws_entries(kitt_id)
      |> Enum.filter(fn {_pid, val} ->
        case only_version do
          nil -> true
          3 -> val == 3
          2 -> val >= 2
          1 -> val < 2
        end
      end)

    if entries == [] do
      false
    else
      json = Jason.encode!(payload)
      Enum.each(entries, fn {pid, _} -> send(pid, {:ws_push, json}) end)
      true
    end
  end

  def broadcast_ws(_, _, _), do: false

  @doc """
  Broadcasts a `0x02` binary `s16le` PCM sub-chunk frame to all connected `v=2` WebSocket clients:
  `<<0x02, chunk_index::unsigned-big-32, sample_rate::unsigned-big-32, pcm_s16le::binary>>`.
  Returns `true` if delivered to >= 1 `v=2` socket.
  """
  def broadcast_ws_pcm(kitt_id, chunk_index, sample_rate, pcm_binary)
      when is_binary(kitt_id) and is_integer(chunk_index) and chunk_index >= 0 and
             is_integer(sample_rate) and sample_rate > 0 and is_binary(pcm_binary) and
             byte_size(pcm_binary) > 0 do
    v2_entries =
      lookup_ws_entries(kitt_id)
      |> Enum.filter(fn {_pid, val} -> val >= 2 end)

    if v2_entries == [] do
      false
    else
      frame =
        <<0x02, chunk_index::unsigned-big-32, sample_rate::unsigned-big-32, pcm_binary::binary>>

      Enum.each(v2_entries, fn {pid, _} -> send(pid, {:ws_push_binary, frame}) end)
      true
    end
  end

  def broadcast_ws_pcm(_, _, _, _), do: false

  defp lookup_ws_entries(kitt_id) do
    case Process.whereis(KittAgent.Talks.WSRegistry) do
      nil -> []
      _pid -> Registry.lookup(KittAgent.Talks.WSRegistry, kitt_id)
    end
  end

  @doc """
  Pushes `content` immediately over WebSocket if a `kitt_talker` client is connected;
  otherwise enqueues it in `KittAgent.Talks.Queue` for HTTP polling fallback.
  """
  def enqueue_or_push(kitt_id, %Content{} = content) when is_binary(kitt_id) do
    payload = %{
      type: "talk",
      id: content.id,
      action: content.action,
      message: content.message,
      mood: content.mood,
      audio_path: content.audio_path,
      is_last: true
    }

    if broadcast_ws(kitt_id, payload) do
      :ok
    else
      KittAgent.Talks.Queue.enqueue(kitt_id, content)
    end
  end

  def clear_queue(kitt_id) do
    KittAgent.Talks.Queue.clear(kitt_id)
  end

  def clear_all_queues do
    KittAgent.Kitts.all_kitts()
    |> Enum.each(fn kitt -> clear_queue(kitt.id) end)
  end

  def queue_length(kitt_id) do
    KittAgent.Talks.Queue.queue(kitt_id) |> length()
  end

  def total_queue_length do
    KittAgent.Kitts.all_kitts()
    |> Enum.map(&queue_length(&1.id))
    |> Enum.sum()
  end
end
