import Config

# Configure your database
#
# The MIX_TEST_PARTITION environment variable can be used
# to provide built-in test partitioning in CI environment.
# Run `mix help test` for more information.
test_database =
  "job_tracker_test" <> (System.get_env("MIX_TEST_PARTITION") || "")

test_ssl_opts =
  case System.get_env("DATABASE_SSL_VERIFY") do
    "false" ->
      [verify: :verify_none]

    _ ->
      [
        verify: :verify_peer,
        cacerts: :public_key.cacerts_get(),
        depth: 99,
        customize_hostname_check: [
          match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
        ]
      ]
  end

case System.get_env("DATABASE_URL") do
  nil ->
    config :job_tracker, JobTracker.Repo,
      username: System.get_env("PGUSER", "postgres"),
      password: System.get_env("PGPASSWORD", "postgres"),
      hostname: System.get_env("PGHOST", "localhost"),
      database: test_database,
      pool: Ecto.Adapters.SQL.Sandbox,
      pool_size: System.schedulers_online() * 2

  database_url ->
    config :job_tracker, JobTracker.Repo,
      url: database_url,
      ssl: true,
      ssl_opts: test_ssl_opts,
      pool: Ecto.Adapters.SQL.Sandbox,
      pool_size: System.schedulers_online() * 2
end

# We don't run a server during test. If one is required,
# you can enable the server option below.
config :job_tracker, JobTrackerWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "SPKb/B3ph4i1Nv1tROBD/efvKMe4uQyTqNjIGWlChuh6asLRJd/1qBTpcgbyWPqL",
  server: false

# Print only warnings and errors during test
config :logger, level: :warning

# Initialize plugs at runtime for faster test compilation
config :phoenix, :plug_init_mode, :runtime

# Enable helpful, but potentially expensive runtime checks
config :phoenix_live_view,
  enable_expensive_runtime_checks: true

# Sort query params output of verified routes for robust url comparisons
config :phoenix,
  sort_verified_routes_query_params: true

# Oban: no cron/plugins in test; enqueue with Oban.insert/1,1 + Oban.drain_queue/1 if needed
config :job_tracker, Oban,
  testing: :manual,
  plugins: false,
  queues: [default: 5]
