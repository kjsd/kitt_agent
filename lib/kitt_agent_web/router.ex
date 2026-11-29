defmodule KittAgentWeb.Router do
  use KittAgentWeb, :router

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {KittAgentWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
  end

  pipeline :api do
    plug :accepts, ["json"]
  end

  scope "/kitt-web", KittAgentWeb do
    pipe_through :browser

    live "/", HomeLive
    live "/kitts", KittLive.Index, :index
    live "/kitts/new", KittLive.Index, :new
    live "/kitts/:id/edit", KittLive.Index, :edit

    live "/activities", ActivityLive.Index, :index
    live "/memories", MemoryLive.Index, :index
    live "/speakers", SpeakerLive.Index, :index
    live "/settings", SettingsLive.Index, :index
  end

  scope "/kitts", KittAgentWeb do
    get "/:id/ws", KittController, :ws
  end

  scope "/kitts", KittAgentWeb do
    pipe_through :api

    get "/", KittController, :index
    get "/:id", KittController, :show

    scope "/:id" do
      post "/talk", KittController, :talk
      post "/talk_audio", KittController, :talk_audio
      get "/talks", KittController, :dequeue_talk
      get "/actions/pending", SystemActionController, :pending
      post "/actions/:content_id/complete", SystemActionController, :complete
      post "/actions/:content_id/fail", SystemActionController, :fail
    end
  end

  scope "/debug", KittAgentWeb do
    pipe_through :api
    get "/uploads", KittController, :debug_uploads
  end
end
