defmodule KittAgent.ContextCache do
  @moduledoc """
  Lock-free ETS cache (`read_concurrency: true`) for per-Kitt hot turn data
  (`Kitt` + `Biography` and latest `Memory` summary), plus `.local` mDNS IPv4
  connection options and debounced turn pre-warming.
  """
  use GenServer

  alias KittAgent.{Kitts, Memories, Configs}
  alias KittAgent.Datasets.Kitt

  @table :kitt_context_cache
  @ttl_ms 30_000
  @prewarm_debounce_ms 3_000

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    ensure_table()
    {:ok, %{}}
  end

  @doc """
  Fetches `%Kitt{biography: ...}` from ETS if fresh, otherwise loads from Postgres and caches it.
  """
  def get_kitt(id) when is_binary(id) and id != "" do
    table = ensure_table()
    now = System.monotonic_time(:millisecond)
    key = {:kitt, id}

    case :ets.lookup(table, key) do
      [{^key, %Kitt{} = kitt, expires_at}] when expires_at > now ->
        kitt

      _ ->
        case safe_load(fn -> Kitts.get_kitt(id) end, nil) do
          %Kitt{} = kitt ->
            :ets.insert(table, {key, kitt, now + @ttl_ms})
            kitt

          nil ->
            nil
        end
    end
  end

  def get_kitt(_), do: nil

  @doc """
  Fetches the latest long-term memory text for `kitt` from ETS if fresh, otherwise queries Postgres.
  Safely returns `""` for unsaved `%Kitt{id: nil}` structs in unit tests.
  """
  def last_memory_content(%Kitt{id: id} = kitt) when is_binary(id) and id != "" do
    table = ensure_table()
    now = System.monotonic_time(:millisecond)
    key = {:memory, id}

    case :ets.lookup(table, key) do
      [{^key, content, expires_at}] when is_binary(content) and expires_at > now ->
        content

      _ ->
        content = safe_load(fn -> Memories.last_content(kitt) end, "")
        :ets.insert(table, {key, content, now + @ttl_ms})
        content
    end
  end

  def last_memory_content(_), do: ""

  @doc """
  Invalidates cached Kitt profile (and associated memory entry if deleted).
  """
  def invalidate_kitt(id) when is_binary(id) do
    if :ets.whereis(@table) != :undefined do
      :ets.delete(@table, {:kitt, id})
    end

    :ok
  end

  def invalidate_kitt(_), do: :ok

  @doc """
  Invalidates cached long-term memory summary for `kitt_id`.
  """
  def invalidate_memory(kitt_id) when is_binary(kitt_id) do
    if :ets.whereis(@table) != :undefined do
      :ets.delete(@table, {:memory, kitt_id})
    end

    :ok
  end

  def invalidate_memory(_), do: :ok

  @doc """
  Clears all entries in the context cache.
  """
  def clear_all do
    if :ets.whereis(@table) != :undefined do
      :ets.delete_all_objects(@table)
    end

    :ok
  end

  @doc """
  Pre-warms ETS context cache and HTTP connection pools when a client begins speaking.
  Debounced per `kitt_id` so rapid frames never stampede.
  """
  def prewarm_async(kitt_id) when is_binary(kitt_id) and kitt_id != "" do
    table = ensure_table()
    now = System.monotonic_time(:millisecond)
    debounce_key = {:prewarm_ts, kitt_id}

    should_run? =
      case :ets.lookup(table, debounce_key) do
        [{^debounce_key, last_ts}] when now - last_ts < @prewarm_debounce_ms -> false
        _ -> true
      end

    if should_run? do
      :ets.insert(table, {debounce_key, now})
      callers = [self() | Process.get(:"$callers", [])]

      Task.start(fn ->
        Process.put(:"$callers", callers)

        if kitt = get_kitt(kitt_id) do
          _ = last_memory_content(kitt)
        end

        _ = Configs.get_config("api_url")
        _ = Configs.get_config("main_model")

        tts_base =
          (Configs.get_config("openai_tts_url") || "http://nina.local:8080/v1")
          |> String.trim_trailing("/")
          |> String.replace_suffix("/v1", "")

        health_url = "#{tts_base}/health"

        _ =
          Req.get(
            health_url,
            connect_options: lan_connect_options(health_url),
            receive_timeout: 1_500,
            retry: false
          )
      end)
    end

    :ok
  end

  def prewarm_async(_), do: :ok

  @doc """
  Forces IPv4 transport on `.local` mDNS LAN hostnames to avoid the 5-second macOS IPv6 AAAA timeout.
  """
  def lan_connect_options(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{host: host} when is_binary(host) ->
        if String.ends_with?(String.downcase(host), ".local") do
          [transport_opts: [inet6: false]]
        else
          []
        end

      _ ->
        []
    end
  end

  def lan_connect_options(_), do: []

  defp ensure_table do
    case :ets.whereis(@table) do
      :undefined ->
        try do
          :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
        rescue
          ArgumentError -> @table
        end

      _tid ->
        @table
    end
  end

  defp safe_load(fun, fallback) do
    try do
      fun.()
    rescue
      _ -> fallback
    catch
      :exit, _ -> fallback
    end
  end
end
