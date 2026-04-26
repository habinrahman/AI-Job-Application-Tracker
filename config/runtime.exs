import Config

# Load project root `.env` files before reading any configuration from the
# environment. In :dev and :test, Dotenvy loads those files; `System.get_env()`
# is merged last so values you export in the shell always win over files.
#
# Production and releases do not use Dotenvy here; set variables on the host.
root_dir = Path.expand("..", __DIR__)

if config_env() in [:dev, :test] do
  # Dotenvy keeps merged vars in-process unless we export them; `System.get_env/1`
  # below must see `.env` values (see Dotenvy moduledoc / `System.put_env/1`).
  vars =
    Dotenvy.source!([
      Path.join(root_dir, ".env"),
      Path.join(root_dir, ".env.#{config_env()}"),
      Path.join(root_dir, ".env.local"),
      System.get_env()
    ])

  JobTracker.DotenvExport.put_os_env(vars)
end

# ## Using releases
#
# If you use `mix release`, you need to explicitly enable the server
# by passing the PHX_SERVER=true when you start it:
#
#     PHX_SERVER=true bin/job_tracker start
#
# Alternatively, you can use `mix phx.gen.release` to generate a `bin/server`
# script that automatically sets the env var above.
if System.get_env("PHX_SERVER") do
  config :job_tracker, JobTrackerWeb.Endpoint, server: true
end

http_port = String.to_integer(System.get_env("PORT", "4000"))

# Do not override `test.exs` endpoint settings here.
if config_env() == :dev do
  config :job_tracker, JobTrackerWeb.Endpoint, http: [ip: {127, 0, 0, 1}, port: http_port]
end

maybe_ipv6 = if System.get_env("ECTO_IPV6") in ~w(true 1), do: [:inet6], else: []

# Supabase: use the "Session mode" or "Direct connection" URI for migrations
# (Ecto needs session features; the transaction pooler on :6543 can break DDL).
# TLS to Supabase (or any managed Postgres). Prefer verify_peer; set
# DATABASE_SSL_VERIFY=false only if you hit hostname/CN issues (not recommended).
supabase_ssl_opts = [
  verify: :verify_none
]

database_url = System.get_env("DATABASE_URL")

cond do
  config_env() == :test ->
    :ok

  is_binary(database_url) and String.trim(database_url) != "" and
      config_env() in [:dev, :prod] ->
    default_pool = if config_env() == :prod, do: "10", else: "5"

    opts = [
      url: String.trim(database_url),
      ssl: true,
      ssl_opts: supabase_ssl_opts,
      pool_size: String.to_integer(System.get_env("POOL_SIZE") || default_pool),
      socket_options: maybe_ipv6
    ]

    opts =
      if config_env() == :dev do
        Keyword.merge(opts,
          stacktrace: true,
          show_sensitive_data_on_connection_error: true
        )
      else
        opts
      end

    config :job_tracker, JobTracker.Repo, opts

  config_env() == :dev ->
    raise """
    DATABASE_URL is missing or empty.

    1. Copy the template:  cp .env.example .env   (or copy on Windows)
    2. Set DATABASE_URL in `.env` to your Supabase Postgres URI (Project Settings → Database).
       Prefer "Session mode" or "Direct connection" (port 5432) for `mix ecto.migrate`.

    3. Run `mix job_tracker.check_env` to see which variables are set (values are hidden).

    Shell exports still override `.env` if you set them after loading.
    """

  config_env() == :prod ->
    raise """
    DATABASE_URL is missing or empty.

    Set it in your host environment or secrets manager (not committed `.env` in production).
    Use the connection string from Supabase (Project Settings → Database).
    Prefer session or direct mode (port 5432) for migrations and releases.
    """

  true ->
    :ok
end

# Optional Supabase client-style keys (for future LiveView / API use).
case System.get_env("SUPABASE_URL") do
  v when is_binary(v) ->
    case String.trim(v) do
      "" ->
        :ok

      url ->
        config :job_tracker, :supabase,
          url: url,
          anon_key: System.get_env("SUPABASE_ANON_KEY"),
          service_role_key: System.get_env("SUPABASE_SERVICE_ROLE_KEY")
    end

  _ ->
    :ok
end

# Google OAuth: prefer GOOGLE_*; fall back to GMAIL_* from .env if you use one set of credentials.
google_client_id =
  System.get_env("GOOGLE_CLIENT_ID") ||
    System.get_env("GMAIL_CLIENT_ID")

google_client_secret =
  System.get_env("GOOGLE_CLIENT_SECRET") ||
    System.get_env("GMAIL_CLIENT_SECRET")

if is_binary(google_client_id) and String.trim(google_client_id) != "" do
  port = System.get_env("PORT", "4000")

  redirect_uri =
    System.get_env("GOOGLE_REDIRECT_URI") ||
      "http://127.0.0.1:#{port}/auth/google/callback"

  config :ueberauth, Ueberauth.Strategy.Google.OAuth,
    client_id: String.trim(google_client_id),
    client_secret: (google_client_secret || "") |> to_string() |> String.trim(),
    redirect_uri: redirect_uri
end

# Optional: refresh token for experiments (normal sign-in stores tokens on the user row).
case System.get_env("GMAIL_REFRESH_TOKEN") do
  v when is_binary(v) ->
    case String.trim(v) do
      "" -> :ok
      t -> config :job_tracker, :gmail_refresh_token, t
    end

  _ ->
    :ok
end

if config_env() == :dev do
  if secret = System.get_env("SECRET_KEY_BASE") do
    trimmed = String.trim(secret)

    if trimmed != "" do
      config :job_tracker, JobTrackerWeb.Endpoint, secret_key_base: trimmed
    end
  end

  phx_host = System.get_env("PHX_HOST") || "localhost"

  config :job_tracker, JobTrackerWeb.Endpoint, url: [host: phx_host, port: http_port]
end

if config_env() == :prod do
  secret_key_base =
    case System.get_env("SECRET_KEY_BASE") do
      v when is_binary(v) ->
        case String.trim(v) do
          "" ->
            raise """
            SECRET_KEY_BASE is missing or empty.

            Generate one:  mix phx.gen.secret
            Set it in your production environment (never commit it).
            """

          t ->
            t
        end

      _ ->
        raise """
        SECRET_KEY_BASE is missing or empty.

        Generate one:  mix phx.gen.secret
        Set it in your production environment (never commit it).
        """
    end

  host =
    case System.get_env("PHX_HOST") do
      v when is_binary(v) ->
        case String.trim(v) do
          "" ->
            raise """
            PHX_HOST is missing or empty.

            Set it to your public hostname (e.g. www.example.com) so URLs and cookies are correct.
            """

          t ->
            t
        end

      _ ->
        raise """
        PHX_HOST is missing or empty.

        Set it to your public hostname (e.g. www.example.com) so URLs and cookies are correct.
        """
    end

  config :job_tracker, :dns_cluster_query, System.get_env("DNS_CLUSTER_QUERY")

  config :job_tracker, JobTrackerWeb.Endpoint,
    url: [host: host, port: 443, scheme: "https"],
    http: [
      ip: {0, 0, 0, 0, 0, 0, 0, 0},
      port: http_port
    ],
    secret_key_base: secret_key_base
end
