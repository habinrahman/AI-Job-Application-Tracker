defmodule JobTrackerWeb.Router do
  use JobTrackerWeb, :router

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {JobTrackerWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
  end

  pipeline :api do
    plug :accepts, ["json"]
  end

  scope "/api", JobTrackerWeb do
    pipe_through :api

    get "/health", HealthController, :show
  end

  scope "/auth", JobTrackerWeb do
    pipe_through :browser

    delete "/logout", AuthController, :delete
    get "/:provider", AuthController, :request
    get "/:provider/callback", AuthController, :callback
  end

  scope "/", JobTrackerWeb do
    pipe_through :browser

    get "/export/applications.csv", ExportController, :applications

    live "/", HomeLive
    live "/dashboard", DashboardLive
    live "/applications/new", ApplicationNewLive
    live "/applications/:id", ApplicationShowLive
  end

  # Other scopes may use custom stacks.
  # scope "/api", JobTrackerWeb do
  #   pipe_through :api
  # end
end
