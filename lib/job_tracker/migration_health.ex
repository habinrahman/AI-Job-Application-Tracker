defmodule JobTracker.MigrationHealth do
  @moduledoc false

  require Logger

  @migrations_dir "priv/repo/migrations"

  @doc """
  When enabled (`config :job_tracker, :log_migration_health_on_boot, true`), logs whether
  any Ecto migrations are still `:down`. This does not replace `Phoenix.Ecto.CheckRepoStatus`.
  """
  def warn_if_pending_migrations do
    if Application.get_env(:job_tracker, :log_migration_health_on_boot, false) do
      try do
        # Repo may still be finishing startup right after the supervisor returns.
        Process.sleep(250)

        dirs = [Application.app_dir(:job_tracker, @migrations_dir)]

        pending =
          JobTracker.Repo
          |> Ecto.Migrator.migrations(dirs, migration_lock: false)
          |> Enum.filter(fn {st, _, _} -> st == :down end)

        if pending == [] do
          Logger.info("[migrations] all migrations applied for JobTracker.Repo")
        else
          lines =
            pending
            |> Enum.map(fn {:down, v, name} -> "  down  #{v}  #{name}" end)
            |> Enum.join("\n")

          Logger.warning("""
          [migrations] #{length(pending)} pending migration(s) — requests will fail until you run:
            mix ecto.migrate
          or:
            mix dev
          Pending:
          #{lines}
          """)
        end
      rescue
        err ->
          Logger.warning(
            "[migrations] could not check pending migrations: #{Exception.message(err)}"
          )
      end
    end

    :ok
  end
end
