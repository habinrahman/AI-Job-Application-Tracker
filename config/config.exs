# This file is responsible for configuring your application
# and its dependencies with the aid of the Config module.
#
# This configuration file is loaded before any dependency and
# is restricted to this project.

# General application configuration
import Config

config :job_tracker,
  ecto_repos: [JobTracker.Repo],
  generators: [timestamp_type: :utc_datetime]

config :job_tracker, Oban,
  repo: JobTracker.Repo,
  plugins: [
    {Oban.Plugins.Pruner, max_age: 60 * 60 * 24 * 7},
    {Oban.Plugins.Cron,
     crontab: [
       {"*/30 * * * *", JobTracker.Workers.SyncWorker}
     ]}
  ],
  queues: [default: 10]

# Configure the endpoint
config :job_tracker, JobTrackerWeb.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  render_errors: [
    formats: [html: JobTrackerWeb.ErrorHTML, json: JobTrackerWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: JobTracker.PubSub,
  live_view: [signing_salt: "gLT/0Php"]

# Configure esbuild (the version is required)
config :esbuild,
  version: "0.25.4",
  job_tracker: [
    args:
      ~w(js/app.js --bundle --target=es2022 --outdir=../priv/static/assets/js --external:/fonts/* --external:/images/* --alias:@=.),
    cd: Path.expand("../assets", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ]

# Configure tailwind (the version is required)
config :tailwind,
  version: "4.1.12",
  job_tracker: [
    args: ~w(
      --input=assets/css/app.css
      --output=priv/static/assets/css/app.css
    ),
    cd: Path.expand("..", __DIR__)
  ]

# Configure Elixir's Logger
config :logger, :default_formatter,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id]

# Use Jason for JSON parsing in Phoenix
config :phoenix, :json_library, Jason

config :ueberauth, Ueberauth,
  providers: [
    google:
      {Ueberauth.Strategy.Google,
       [
         default_scope: "email profile https://www.googleapis.com/auth/gmail.readonly",
         access_type: "offline",
         prompt: "consent"
       ]}
  ]

# Windows: avoid symlink warning when colocated JS is unused
config :phoenix_live_view, :colocated_js, disable_symlink_warning: true

# Import environment specific config. This must remain at the bottom
# of this file so it overrides the configuration defined above.
import_config "#{config_env()}.exs"
