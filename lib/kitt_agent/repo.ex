defmodule KittAgent.Repo do
  use Ecto.Repo,
    otp_app: :kitt_agent,
    adapter: Ecto.Adapters.Postgres

  @impl true
  def init(_type, config) do
    {:ok, Keyword.put(config, :types, KittAgent.PostgrexTypes)}
  end
end
