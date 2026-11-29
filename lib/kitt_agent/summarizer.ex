defmodule KittAgent.Summarizer do
  @moduledoc """
  Legacy entry-point preserved for supervision tree compatibility;
  delegates session consolidation to `KittAgent.MemoryMind.Hippocampus`.
  """
  use GenServer

  alias KittAgent.Datasets.Kitt
  alias KittAgent.Kitts
  alias KittAgent.MemoryMind.Hippocampus

  def start_link(_opts \\ []) do
    GenServer.start_link(__MODULE__, :ok, name: __MODULE__)
  end

  def exec(%Kitt{id: id}), do: GenServer.cast(__MODULE__, {:exec, id})

  @impl GenServer
  def init(:ok), do: {:ok, :ok}

  @impl GenServer
  def handle_cast({:exec, id}, state) do
    case Kitts.get_kitt(id) do
      %Kitt{} = kitt ->
        _ = Hippocampus.consolidate_session(kitt)
        :ok

      _ ->
        :ok
    end

    {:noreply, state}
  end
end
