defmodule KittAgent.TTS.RequestBroker do
  use Rpcsdk.RequestBroker,
    supervisor: KittAgent.TTS.Supervisor,
    registry: KittAgent.TTS.Registry

  alias KittAgent.Datasets.{Kitt, Content}
  alias KittAgent.Events
  alias KittAgent.Requests

  require Logger

  def exec(%Kitt{} = kitt, content, opts \\ []) do
    callers = [self() | Process.get(:"$callers", [])]
    cast_stub(:exec, kitt, [content, Keyword.put_new(opts, :callers, callers)])
  end

  @impl Rpcsdk.RequestBroker
  def get_key(%Kitt{id: id}), do: id

  @impl true
  def handle_cast({:exec, kitt, %Content{} = c, opts}, s) when is_list(opts) do
    if callers = opts[:callers] do
      Process.put(:"$callers", callers)
    end

    Requests.process_tts(c, kitt, Keyword.delete(opts, :callers))
    {:noreply, s}
  end

  def handle_cast({:exec, kitt, %Content{} = c}, s) do
    Requests.process_tts(c, kitt, [])
    {:noreply, s}
  end

  def handle_cast({:exec, kitt, id, opts}, s) when is_list(opts) do
    if callers = opts[:callers] do
      Process.put(:"$callers", callers)
    end

    with %Content{} = c <- Events.get_content(id) do
      Requests.process_tts(c, kitt, Keyword.delete(opts, :callers))
    else
      _ ->
        Logger.error("TTS: Content #{id} not found.")
    end

    {:noreply, s}
  end

  def handle_cast({:exec, kitt, id}, s) do
    # Reload content to ensure we have latest state and associations
    with %Content{} = c <- Events.get_content(id) do
      Requests.process_tts(c, kitt, [])
    else
      _ ->
        Logger.error("TTS: Content #{id} not found.")
    end

    {:noreply, s}
  end
end
