defmodule Mix.Tasks.JobTracker.CheckEnv do
  @moduledoc """
  Loads `.env` with Dotenvy (when available) and prints which expected variables
  are set or missing. Secret values are never printed.
  """

  use Mix.Task

  @shortdoc "Reports set/missing env vars (loads .env; never prints values)"

  @keys ~w(
    DATABASE_URL SECRET_KEY_BASE PHX_HOST PORT
    GOOGLE_CLIENT_ID GOOGLE_CLIENT_SECRET GOOGLE_REDIRECT_URI
    GMAIL_CLIENT_ID GMAIL_CLIENT_SECRET GMAIL_REFRESH_TOKEN
    SUPABASE_URL SUPABASE_ANON_KEY SUPABASE_SERVICE_ROLE_KEY
    INTERVIEW_GMAIL_ALLOWLIST JOB_TRACKER_PARSER_DEBUG
    POOL_SIZE ECTO_IPV6 PHX_SERVER DNS_CLUSTER_QUERY
    DATABASE_SSL_VERIFY MIX_ENV
  )

  @impl Mix.Task
  def run(_args) do
    load_local_dotenv()

    Mix.shell().info("Environment check (Mix.env()=#{Mix.env()}) — values are never shown:\n")

    for key <- @keys do
      ok? = present?(System.get_env(key))
      status = if(ok?, do: "set", else: "missing")
      Mix.shell().info("  #{String.pad_trailing(key, 28)} #{status}")
    end

    Mix.shell().info("")

    if Mix.env() == :dev and not present?(System.get_env("DATABASE_URL")) do
      Mix.shell().error(
        "DATABASE_URL is missing. Copy .env.example to .env, set DATABASE_URL, then run mix ecto.migrate."
      )

      exit({:shutdown, 1})
    else
      :ok
    end
  end

  defp load_local_dotenv do
    if Mix.env() in [:dev, :test] do
      root = Mix.Project.project_file() |> Path.dirname()

      vars =
        Dotenvy.source!([
          Path.join(root, ".env"),
          Path.join(root, ".env.#{Mix.env()}"),
          Path.join(root, ".env.local"),
          System.get_env()
        ])

      JobTracker.DotenvExport.put_os_env(vars)
    end
  end

  defp present?(v) when is_binary(v), do: String.trim(v) != ""
  defp present?(_), do: false
end
